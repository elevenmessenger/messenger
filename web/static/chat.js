// The multi-thread chat app (see docs/threads-and-dms.md). One instance holds
// many threads — DMs, groups, and "Notes" (self). Each thread has its own AES
// key, wrapped to each member's user public key; this browser unwraps with the
// session's user private key. The server only ever relays opaque ciphertext.
//
// MVP scope: thread list + DMs/groups + text messaging + roster picker, with a
// master-detail layout (desktop) and list↔thread navigation (mobile). Reactions,
// attachments, edits, link cards, and push are deferred to a follow-up.
import {
  importKey,
  encrypt,
  decrypt,
  encryptBytes,
  decryptBytes,
  generateKey,
  generateUserKeypair,
  wrapThreadKey,
  unwrapThreadKey,
  randomSecret,
  deriveInvite,
} from "/static/crypto.js";
import {
  shouldSend,
  fileAllowed,
  fileMime,
  fileIcon,
  normalizeTheme,
  normalizeAppearance,
  colorScheme,
  composerToken,
  pinnedFirst,
  ownMessage,
  sanitizeActions,
  memberCountLabel,
} from "/static/ui.js";
import { richTokens, blockTokens, firstLink, typingSummary, replySnippet, formatBytes, autoGroupTitle, emojiOnlyCount, youtubeId } from "/static/format.js";
import { emojify, emojiMatches } from "/static/emoji.js";
import { MESSAGE_TYPE_TYPING } from "/static/message.js";
import {
  setEmitTransport,
  setScheduleTransport,
  setEphemeralTransport,
  setStateSaver,
  setCurrentUser,
  setAppThreadResolver,
  setToast,
  setDefaultBot,
  setThreadOpener,
  runCommand,
  commandCatalog,
  buildLocalNotice,
  isAppType,
  foldEvent,
  foldHostEvent,
  deliverEphemeral,
  appPreview,
  appUnread,
  resetThread,
  seedThread as seedAppThread,
  takeSnapshot,
  notifyLive,
  renderSurfaces,
  renderApp as renderMiniApp,
  appByName,
  appWantsChatView,
  personalApps,
  messageActionsFor,
  renderInline as renderAppLine,
} from "/static/apps.js";
// Register the mini-apps (side-effect imports). Each is a single self-contained
// file (JS + its own CSS). Personal apps get their own sidebar thread; shared
// apps run inside a chat; system apps (the chat feed) are mounted explicitly.
import "/static/apps/todo.js";
import "/static/apps/remind.js";
import "/static/apps/bookmarks.js";
import "/static/apps/poll.js";
import "/static/apps/board.js";
import { setHost as setChatAppHost, setConnected as setChatAppConnected } from "/static/apps/chat.js";
import { parseInviteFragment, buildInviteFragment } from "/static/invite.js";
import { qrCanvas } from "/static/qrcode.js";
import { initBackupBanner, canRestore, launchRestore, checkRestoreReturn } from "/static/backup.js";
import {
  needsHomeScreen,
  pushAvailable,
  pushEnabled,
  pushDenied,
  registerSW,
  subscribePush,
  unsubscribePush,
  isSubscribed,
  idbSet,
} from "/static/push.js";

const SESSION_KEY = "lchat_session";
const ACTIVE_KEY = "lchat_active"; // last-open thread id, so a refresh lands back in it
const isCoarse = matchMedia("(pointer: coarse)").matches;
const MAX_UPLOAD = 25 * 1024 * 1024; // matches maxUploadBytes (main.go)
const MAX_IMAGE_DIM = 2048; // long-edge cap; bigger images are downscaled in-browser

// ---- themes -------------------------------------------------------------
// The colour theme + appearance are a purely local preference (localStorage),
// never sent to the server. Valid values + defaults live in ui.js; the palettes
// live in style.css; a tiny copy of this list runs pre-paint in the page <head>.
const THEME_KEY = "lchat_theme";
const APPEARANCE_KEY = "lchat_appearance";
// Picker swatch colour + the light/dark surface colour (the mobile status-bar
// tint). Keep keys in sync with THEMES in ui.js.
const THEME_META = {
  litroom: { name: "Lit Room", disc: "#ffb23e", panel: { light: "#fff8f0", dark: "#241a1e" } },
  lagoon: { name: "Lagoon", disc: "#16a4a0", panel: { light: "#f3fbfa", dark: "#0c2a29" } },
  sunny: { name: "Sunny", disc: "#ffc62e", panel: { light: "#fffaf0", dark: "#241d12" } },
  plum: { name: "Plum", disc: "#9d5cd6", panel: { light: "#fdf8fd", dark: "#221829" } },
  linen: { name: "Linen", disc: "#7d94a8", panel: { light: "#f5f1ea", dark: "#211f1b" } },
  classic: { name: "Classic", disc: "#5b6cff", panel: { light: "#ffffff", dark: "#1d2026" } },
};
const THEME_ORDER = ["litroom", "lagoon", "sunny", "plum", "linen", "classic"];

const currentTheme = () => normalizeTheme(localStorage.getItem(THEME_KEY));
const currentAppearance = () => normalizeAppearance(localStorage.getItem(APPEARANCE_KEY));

// Reflect the choice onto <html>: data-theme drives the palette, color-scheme
// drives light-dark(), and the meta tag keeps the status bar in step.
function applyTheme(theme, appearance) {
  const root = document.documentElement;
  root.dataset.theme = theme;
  root.style.colorScheme = colorScheme(appearance);
  const dark =
    appearance === "dark" ||
    (appearance !== "light" && matchMedia("(prefers-color-scheme: dark)").matches);
  const meta = document.querySelector('meta[name="theme-color"]');
  if (meta) meta.setAttribute("content", THEME_META[theme].panel[dark ? "dark" : "light"]);
}
function setTheme(theme) {
  localStorage.setItem(THEME_KEY, theme);
  applyTheme(theme, currentAppearance());
}
function setAppearance(appearance) {
  localStorage.setItem(APPEARANCE_KEY, appearance);
  applyTheme(currentTheme(), appearance);
}
// Re-tint the status bar when the OS flips light/dark and we're following it.
matchMedia("(prefers-color-scheme: dark)").addEventListener("change", () => {
  if (currentAppearance() === "system") applyTheme(currentTheme(), "system");
});
applyTheme(currentTheme(), currentAppearance());

// ---- action chips ---------------------------------------------------------
// One-tap buttons a helper attaches to its reply ("Switch to dark" etc.).
// Consent-based by design: nothing runs until the member taps — payloads
// aren't sender-signed, so a chip is a *suggestion*, and the whitelist in
// ui.js keeps every runnable action harmless and reversible.
const CHIP_RUNNERS = {
  set_theme: (a) => {
    setTheme(a.theme);
    return `${THEME_META[a.theme].name} ✓`;
  },
  set_appearance: (a) => {
    setAppearance(a.appearance);
    return { light: "Light ✓", dark: "Dark ✓", system: "Following your device ✓" }[a.appearance];
  },
  open_theme_picker: () => (showThemePicker(), null),
  open_profile: () => (editProfile(), null),
};
const chipLabel = (a) =>
  a.label ||
  {
    set_theme: `Switch to ${(THEME_META[a.theme] || {}).name || a.theme}`,
    set_appearance: { light: "Switch to light", dark: "Switch to dark", system: "Follow my device" }[a.appearance],
    open_theme_picker: "Open theme picker",
    open_profile: "Edit my profile",
  }[a.type];

function buildActionChips(actions) {
  const row = document.createElement("div");
  row.className = "chip-row";
  for (const a of actions) {
    const b = document.createElement("button");
    b.className = "action-chip";
    b.textContent = chipLabel(a);
    b.onclick = () => {
      const done = CHIP_RUNNERS[a.type](a);
      if (done) {
        b.textContent = done; // applied in place — show it stuck
        b.disabled = true;
      }
    };
    row.appendChild(b);
  }
  return row;
}

// Theme picker sheet (kebab → Theme): an appearance segmented control + a grid
// of colour swatches. Both apply live and persist; nothing leaves the browser.
function showThemePicker() {
  const backdrop = modal();
  const card = backdrop.querySelector(".sheet");

  const h = document.createElement("h2");
  h.textContent = "Theme";
  card.appendChild(h);

  const apLabel = document.createElement("label");
  apLabel.className = "field-label";
  apLabel.textContent = "Appearance";
  card.appendChild(apLabel);

  const seg = document.createElement("div");
  seg.className = "appearance-seg";
  const appBtns = {};
  for (const [val, lab] of [
    ["light", "Light"],
    ["system", "System"],
    ["dark", "Dark"],
  ]) {
    const b = document.createElement("button");
    b.type = "button";
    b.textContent = lab;
    b.setAttribute("aria-pressed", String(currentAppearance() === val));
    b.onclick = () => {
      setAppearance(val);
      for (const [v, el] of Object.entries(appBtns)) el.setAttribute("aria-pressed", String(v === val));
    };
    appBtns[val] = b;
    seg.appendChild(b);
  }
  card.appendChild(seg);

  const thLabel = document.createElement("label");
  thLabel.className = "field-label";
  thLabel.textContent = "Scheme";
  thLabel.style.marginTop = "14px";
  card.appendChild(thLabel);

  const grid = document.createElement("div");
  grid.className = "theme-grid";
  const swatches = {};
  for (const id of THEME_ORDER) {
    const b = document.createElement("button");
    b.type = "button";
    b.className = "theme-swatch" + (currentTheme() === id ? " active" : "");
    const disc = document.createElement("span");
    disc.className = "disc";
    disc.style.background = THEME_META[id].disc;
    const nm = document.createElement("span");
    nm.textContent = THEME_META[id].name;
    b.appendChild(disc);
    b.appendChild(nm);
    b.onclick = () => {
      setTheme(id);
      for (const [v, el] of Object.entries(swatches)) el.classList.toggle("active", v === id);
    };
    swatches[id] = b;
    grid.appendChild(b);
  }
  card.appendChild(grid);

  const foot = document.createElement("div");
  foot.className = "sheet-foot";
  const done = document.createElement("button");
  done.textContent = "Done";
  done.onclick = () => backdrop.remove();
  foot.appendChild(done);
  card.appendChild(foot);
}

let pending = []; // attachments staged in the composer, to send with the next message
let attachSeq = 0; // local id counter for staged attachments (drives per-chip removal)
const blobURLs = {}; // blob id -> decrypted object URL (cache)
let instanceKey = null; // shared key for all-members content (profile photos)
let instanceKeyB64 = null;
const avatarURLs = {}; // user id -> decrypted profile-photo object URL (cache)

// The fixed reaction set (mirrors allowedReactions in hub.go).
const REACTIONS = ["👍", "❤️", "😂", "😮", "😢", "🎉"];
const EDIT_WINDOW_MS = 15 * 60 * 1000; // mirrors editWindow (hub.go); server enforces it

// Typing indicators. While you're typing we re-broadcast every TYPING_INTERVAL_MS
// so others know you're still at it; each beat tells them to keep showing it for
// TYPING_EXPIRY_S — comfortably longer than the beat, so a single late/dropped
// beat doesn't flicker, and once you stop the receivers expire it on their own.
const TYPING_INTERVAL_MS = 10000;
const TYPING_EXPIRY_S = 15;

// Open a burst with a centered time separator when consecutive messages are more
// than this far apart (or land on a different day), rather than stamping each one.
// An exact per-message time is still available on hover (desktop).
const TIME_SEPARATOR_GAP_MS = 15 * 60 * 1000;

// Curved reply arrow (hover affordance, swipe icon, composer banner).
const ICON_REPLY =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<polyline points="9 17 4 12 9 7"></polyline>' +
  '<path d="M20 18v-2a4 4 0 0 0-4-4H4"></path></svg>';
// Optically-centered close cross (the reply banner's cancel button).
const ICON_X =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" ' +
  'stroke-linecap="round" aria-hidden="true">' +
  '<line x1="6" y1="6" x2="18" y2="18"></line>' +
  '<line x1="18" y1="6" x2="6" y2="18"></line></svg>';
// Pencil, for the desktop hover edit affordance on your own messages.
const ICON_EDIT =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<path d="M12 20h9"></path>' +
  '<path d="M16.5 3.5a2.1 2.1 0 0 1 3 3L7 19l-4 1 1-4Z"></path></svg>';
// Smiley, for the desktop hover "react" affordance (opens the emoji picker).
const ICON_REACT =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<circle cx="12" cy="12" r="9"></circle>' +
  '<path d="M8 14s1.5 2 4 2 4-2 4-2"></path>' +
  '<line x1="9" y1="9" x2="9.01" y2="9"></line>' +
  '<line x1="15" y1="9" x2="15.01" y2="9"></line></svg>';
// Trash, for the "Delete" action in the message picker.
const ICON_TRASH =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<polyline points="3 6 5 6 21 6"></polyline>' +
  '<path d="M19 6l-1 14a2 2 0 0 1-2 2H8a2 2 0 0 1-2-2L5 6m3 0V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2"></path></svg>';
// Filled play triangle, for the click-to-play YouTube card.
const ICON_PLAY =
  '<svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">' +
  '<path d="M8 5.5v13a1 1 0 0 0 1.53.85l10.2-6.5a1 1 0 0 0 0-1.7L9.53 4.65A1 1 0 0 0 8 5.5z"></path></svg>';
// Filled pushpin marking pinned chats in the thread list — solid so it stays
// crisp at ~12px, tilted via CSS for the classic "tacked on" look.
const ICON_PIN =
  '<svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">' +
  '<path d="M16 9V4h1c.55 0 1-.45 1-1s-.45-1-1-1H7c-.55 0-1 .45-1 1s.45 1 1 1h1v5c0 1.66-1.34 ' +
  '3-3 3v2h5.97v7l1 1 1-1v-7H19v-2c-1.66 0-3-1.34-3-3z"></path></svg>';
// Overlapping pages, for the "Copy" action in the mobile long-press menu.
const ICON_COPY =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<rect x="9" y="9" width="12" height="12" rx="2"></rect>' +
  '<path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"></path></svg>';

// These five always ALIAS the open thread's feed-cache entry (see feedCache /
// bindThreadState). All the render/update code operates on "the active thread"
// through them; switching threads just re-points them at another cache entry.
let msgEls = {}; // message id -> its .msg element (for live reaction/edit updates)
let msgData = {}; // message id -> { mine, createdAt, data, replyMeta } (edit/reply)
// Reply threading, keyed by the parent's message id: how many replies it has
// (drives the "N Replies" tag) and the tag element to repaint as they arrive.
let replyCounts = {};
let replyCountEls = {};
let myReactions = new Set(); // "<msgId>|<emoji>" the current user has reacted with
let editing = null; // message id being edited, or null
let replyingTo = null; // { id, name, snippet } being replied to, or null
let typeahead = null; // active composer autocomplete: { kind, start, items, index } or null

// Typing presence (for the open thread only): sender name -> epoch ms at which
// their "typing" lapses, plus the timers driving our own beat and the receiver
// expiry sweep.
const typingUntil = new Map();
let typingSweep = null;
let typingBeat = null;
let typingIdle = null;
let typingEl = null; // the in-feed "X is typing…" row (created lazily by renderTyping)

const app = document.getElementById("app");
// The native shell (iOS/macOS) injects window.__lchatEmbed at documentStart with
// everything needed to render ONE thread: {token, name, myUserId, threadId,
// threadKey, instanceKey?}. In embed mode we render just that thread's feed — the
// app draws its own sidebar, title bar and composer. The user *private* key is
// never handed to the webview: native unwraps the thread key and passes only it,
// so a single thread's page can't reach any other thread's content.
const embed = window.__lchatEmbed || null;
let session = embed ? { token: embed.token, name: embed.name } : loadSession();

// Post a message back to the native shell's "lchat" handler (no-op in a browser).
function nativePost(msg) {
  try {
    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.lchat) {
      window.webkit.messageHandlers.lchat.postMessage(msg);
    }
  } catch {}
}
// Surface a problem to the user. In the webview an alert() would freeze the page
// (a modal dialog blocks the native message channel), so route errors to the shell.
function notifyError(msg) {
  if (embed) nativePost({ error: msg });
  else alert(msg);
}

// Native dropdown menus (macOS app only). The Mac shell registers an "lchatMenu"
// handler; when present, a kebab renders as a real NSMenu instead of the in-page
// HTML menu. We mirror the live DOM menu — each visible .menu-item becomes a
// native item — and picking one just .click()s the real button, so there's a
// single source of truth for what every option does and says.
const nativeMenu =
  (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.lchatMenu) || null;
let nativeMenuSeq = 0;
const nativeMenuPending = new Set();

// Pop up `menuEl`'s items as a native menu, anchored under `anchorEl`. Skips
// items the web layer has hidden (inline display:none — group-only entries, the
// notifications toggle where push is unusable), so the native menu matches
// exactly what the HTML one would show.
function openNativeMenu(menuEl, anchorEl) {
  const items = [...menuEl.querySelectorAll(".menu-item")]
    .filter((el) => el.style.display !== "none")
    .map((el) => ({ id: el.id, label: el.textContent.trim(), danger: el.classList.contains("danger") }));
  if (!items.length) return;
  const token = ++nativeMenuSeq;
  nativeMenuPending.add(token);
  const r = anchorEl.getBoundingClientRect();
  nativeMenu.postMessage({ token, items, anchor: { x: r.left, y: r.top, w: r.width, h: r.height } });
}

// Called by the Mac shell after the user picks an item (id) or dismisses the
// menu (id null). Clicking the real button runs the identical handler the HTML
// item would have. Idempotent: an unknown/spent token is ignored.
window.__lchatMenuPick = (token, id) => {
  if (!nativeMenuPending.delete(token) || !id) return;
  const item = document.getElementById(id);
  if (item) item.click();
};

// App state.
let roster = []; // [{user_id, label, public_key}]
let myUserId = "";
let threads = []; // server Thread objects (id, kind, name_blob, members, wrapped)
const threadKeys = {}; // thread id -> CryptoKey
const threadKeyB64 = {}; // thread id -> raw key (base64url), to wrap for new members
const threadName = {}; // thread id -> display name
const threadApp = {}; // thread id -> mini-app name, for a kind=="self" app-thread
// A thread's chosen VIEW. "chat" (a DM-style conversation) is always the default
// view; an app-thread also offers the "interface" view (its interactive UI). More
// views (custom, per-thread) are planned — a view dropdown, not just this toggle.
// Sticks per thread for the session. Only meaningful when threadApp[id] is set.
const appThreadView = {}; // thread id -> "chat" | "interface"
const threadPreview = {}; // thread id -> last-message snippet
// Pending-invite links, keyed by the (pending DM) thread id. Only known in the
// session that minted them — the secret never reaches the server, so it can't be
// recovered after a reload (the pending chat offers "re-send" to mint a fresh one).
const inviteLinks = {};
const unread = {}; // thread id -> bool
const hidden = {}; // thread id -> bool: closed (hidden from the list), synced from the server
const pinned = {}; // thread id -> bool: pinned to the top of the list, synced from the server
let chatFilter = ""; // lowercased substring filtering the thread list (search box)
let activeId = null;
let ws = null;
let everConnected = false; // has the socket ever opened? (distinguishes reconnect from first connect)
let wsConnected = false; // is the socket open right now? (gates the send button while reconnecting)
let pingTimer = null; // keepalive ping interval while the socket is open
let reconnectStatusTimer = null; // delays the "Reconnecting…" pill past a brief blip

// If we've just returned from the home server's /restore page, adopt the
// recovered session before routing (checkRestoreReturn writes it to storage).
// Otherwise route straight away — the extra tick only happens on a real return.
if (!embed && !session && location.hash.includes("lchat_restore=")) {
  checkRestoreReturn().then((restored) => {
    if (restored) session = loadSession();
    route();
  });
} else {
  route();
}

function route() {
  if (embed) return bootEmbed();
  if (!session) return showNoInvite();
  if (needsHomeScreen() && localStorage.getItem("lchat_a2hs") !== "done") {
    return showA2HS(boot);
  }
  boot();
}

async function boot() {
  try {
    await ensurePubkey();
    await loadRoster();
    await Promise.all([setupInstanceKey(), loadThreads()]);
    // Names are encrypted under the instance key, which is only ready now — decrypt
    // the roster and publish our own (new joiner, or migrating an old plaintext name).
    await decryptRosterLabels();
    await recomputeThreadNames(); // titles were cached (by loadThreads) before the key was ready
    syncThreadKeysToSW(); // and so were the SW's notification titles
    await publishMyLabel();
    const opened = renderApp(); // paints the shell; opens the initial thread (async)
    connectWS();
    registerSW(session); // best-effort; subscribes if notifications already on
    startHeartbeat();
    initBackupBanner(session); // inline sidebar nudge to back up access with a passkey
    // Tapping a notification while a tab is already open posts us the thread to
    // open (the SW can't navigate a live SPA) — jump straight to it.
    if (navigator.serviceWorker) {
      navigator.serviceWorker.addEventListener("message", (e) => {
        if (e.data && e.data.type === "open-thread" && e.data.thread) openThreadById(e.data.thread);
      });
    }
    // Reveal only once the initial feed is loaded + scrolled — so the first paint
    // is the finished layout, not an empty feed that then jumps to the bottom.
    await opened;
    // With the open thread in place, warm the other visible chats in the background
    // so the first tap into any of them is instant (no fetch flash).
    prebuildVisibleThreads();
  } catch (e) {
    console.error(e);
    app.innerHTML =
      `<div class="center"><div class="card"><h1>Something went wrong</h1>` +
      `<p>Couldn't load your chats. Try reloading.</p></div></div>`;
  } finally {
    hideLoading();
  }
}

// Fade out and remove the full-screen loading cover (shown until the app's first
// meaningful paint). Idempotent — safe to call from any entry path.
function hideLoading() {
  const el = document.getElementById("app-loading");
  if (!el) return;
  el.classList.add("hidden");
  setTimeout(() => el.remove(), 250); // after the CSS fade
}

// Embed bootstrap: render a single thread's feed for the native shell. Skips the
// normal roster/instance/thread *unwrap* path (the webview has no user private key)
// — native already unwrapped this thread's key and handed it over. Everything past
// that (feed render, send, reactions, edits, typing, attachments) is reused as-is.
async function bootEmbed() {
  document.body.classList.add("native-embed");
  try {
    myUserId = embed.myUserId || "";
    setCurrentUser(myUserId, session.name);
    await loadRoster(); // token-only; gives sender labels + profile photos
    if (embed.instanceKey) {
      try {
        instanceKeyB64 = embed.instanceKey;
        instanceKey = await importKey(embed.instanceKey);
      } catch {}
    }
    const tid = embed.threadId;
    threadKeyB64[tid] = embed.threadKey;
    threadKeys[tid] = await importKey(embed.threadKey);
    // Fetch thread objects for kind/members/name_blob, but only the active thread
    // has a key — the others can't be unwrapped here without the private key.
    try {
      const r = await (await fetch(`/api/threads?token=${encodeURIComponent(session.token)}`)).json();
      threads = r.threads || [];
    } catch {
      threads = [];
    }
    if (!threads.find((t) => t.id === tid)) threads.push({ id: tid, kind: "dm", members: [] });
    threadName[tid] = await displayName(threads.find((t) => t.id === tid));
    renderApp();
    await openThread(tid);
    connectWS();
    installNativeBridge();
    startHeartbeat();
  } catch (e) {
    console.error(e);
    nativePost({ error: "Couldn't open this chat." });
  } finally {
    hideLoading();
  }
}

// The bridge the native composer drives: forward typed text and staged photos into
// the one crypto/WebSocket path (chat.js). Mirrors the hooks ChatView's WebBridge
// calls; staged-attachment state + errors are posted back on the "lchat" handler.
function installNativeBridge() {
  window.lchatNative = {
    // Returns whether the text was accepted (socket open + something to send), so
    // the native field knows whether to clear itself. When the chat app drives
    // this thread, the app's composer handlers take over (same contract).
    sendText(text) {
      if (!ws || ws.readyState !== WebSocket.OPEN) return false;
      if (chatAppNative) return chatAppNative.sendText(text);
      const t = (text || "").trim();
      if (!t && !pending.length) return false;
      sendMessage(t);
      stopTyping(); // sending means you've stopped typing (mirrors the web submit)
      return true;
    },
    // The native composer's keystrokes: beat "typing" to the thread while there's
    // text, stop when it empties (mirrors the web composer's input handler).
    typing(hasText) {
      if (chatAppNative) return chatAppNative.typing(hasText);
      if (hasText) noteTyping();
      else stopTyping();
    },
    // Stage a photo picked by the native + button (base64, standard alphabet). The
    // web composer only handles images; anything else is rejected with an error.
    stageAttachment(att) {
      try {
        if (!att || !att.type || !att.type.startsWith("image/")) {
          nativePost({ error: "Only photos can be attached." });
          return;
        }
        const bin = atob(att.b64);
        const bytes = new Uint8Array(bin.length);
        for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
        const file = new File([bytes], att.name || "photo.jpg", { type: att.type });
        if (chatAppNative) chatAppNative.stage(file);
        else addAttachment(file);
      } catch {
        nativePost({ error: "Couldn't attach that photo." });
      }
    },
    // The native reply banner's ✕ — clears the staged reply on both sides
    // (cancelReply posts {replying: null} back).
    cancelReply() {
      if (chatAppNative) return chatAppNative.cancelReply();
      cancelReply();
    },
    // The native edit banner's ✕ — drops edit mode (cancelEdit posts
    // {editing: null} back so the native banner + prefilled composer clear).
    cancelEdit() {
      if (chatAppNative) return chatAppNative.cancelEdit();
      cancelEdit();
    },
    // Composer typeahead for the native input: same token detection + ranking
    // as the web menu (composerToken + typeaheadItems). caret is a UTF-16
    // offset, matching JS string indexing. Returns {start, items} or null.
    typeahead(text, caret) {
      const tok = composerToken(text, caret);
      if (!tok) return null;
      const items = typeaheadItems(tok).map((it) => ({
        label: it.glyph ? `${it.glyph} :${it.code}:` : it.name,
        insert: it.insert,
      }));
      return items.length ? { start: tok.start, items } : null;
    },
    // Called when this thread's (possibly cached) webview lands on screen —
    // a notification tap, foregrounding the app, or returning from another
    // chat. A parked page keeps receiving messages, but with rendering
    // suspended their smooth-scroll pinning never runs, so the feed resumes
    // shy of the newest message. Re-pin via the settle loop — a one-shot
    // scrollTop write here gets clamped by WebKit's resume-time layout —
    // unless the user had deliberately scrolled up into history.
    //
    // `force` (a notification tap) overrides that hold: the message you were
    // pinged about is the newest one, so jump to it even if the parked feed
    // had been scrolled up.
    didAttach(force) {
      if (chatAppNative) return chatAppNative.didAttach(force);
      const feed = document.getElementById("feed");
      if (feed && (force || feedAtBottom)) pinFeedToBottom(feed, openSeq);
    },
  };
}

// ---- data ---------------------------------------------------------------

function ensurePubkey() {
  return fetch("/api/pubkey", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ token: session.token, public_key: session.userPub }),
  });
}

async function loadRoster() {
  const r = await (await fetch(`/api/roster?token=${encodeURIComponent(session.token)}`)).json();
  roster = r.roster || [];
  // In embed mode the shell tells us our user id up front (it can't be matched by
  // public key — the webview never holds one). Otherwise find ourselves by pubkey.
  if (!myUserId) {
    const me = roster.find((e) => e.public_key === session.userPub);
    myUserId = me ? me.user_id : "";
  }
  setCurrentUser(myUserId, session.name); // let apps do per-user logic (e.g. poll "your vote")
  if (instanceKey) await decryptRosterLabels();
}

// People's display names arrive encrypted under the instance key (label_blob).
// Decrypt them into .label so the synchronous rosterLabel() can read them. Bots
// carry a plaintext .label and no blob; a not-yet-migrated person keeps whatever
// plaintext .label they still have as a fallback.
async function decryptRosterLabels() {
  if (!instanceKey) return;
  await Promise.all(
    roster.map(async (e) => {
      if (e.label_blob) {
        try {
          e.label = await decrypt(instanceKey, e.label_blob);
        } catch {}
      }
    }),
  );
}

// Publish our own display name, encrypted under the instance key — for a fresh
// joiner, and to migrate anyone whose name is still stored in plaintext. The
// server only ever stores the blob.
async function publishMyLabel() {
  if (!instanceKey || !myUserId || !session.name) return;
  const me = roster.find((e) => e.user_id === myUserId);
  if (me && me.label_blob && me.label === session.name) return; // already correct
  try {
    const blob = await encrypt(instanceKey, session.name);
    await fetch("/api/label", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token, label_blob: blob }),
    });
    if (me) {
      me.label = session.name;
      me.label_blob = blob;
    }
  } catch {}
}

function rosterLabel(userId) {
  const e = roster.find((x) => x.user_id === userId);
  return e && e.label ? e.label : "Someone";
}

// A small "BOT" tag to mark an agent in the roster picker, so it's clear before
// you add it that it isn't a person. Self-contained styling (no CSS dependency).
// Accent by default (a discovery cue in pickers/lists); pass muted=true inline
// on messages, where it repeats on every reply and bright accent reads as noise.
function agentTag(muted, kind) {
  const t = document.createElement("span");
  const ai = kind === "ai";
  t.textContent = ai ? "AI" : "BOT";
  t.title = ai
    ? "An AI helper — what you send it is sent to an AI provider to answer"
    : "An automated helper (bot), not a person — it runs on this server";
  // The chip is centered by its flex parent (each name line is a flex row with
  // align-items:center — see the call sites), so it needs no baseline nudge;
  // flex:none keeps it from shrinking, line-height:1 keeps the box tight.
  t.style.cssText =
    "flex:none;margin-left:6px;font-size:0.7em;line-height:1;font-weight:600;letter-spacing:0.03em;padding:2px 5px;border-radius:6px;vertical-align:middle;" +
    (muted ? "background:var(--border,#ddd);color:var(--muted,#666);" : "background:var(--accent,#888);color:#fff;");
  return t;
}

// A picker row's name: the label, plus for agents the BOT tag and the admin's
// one-line description (the Helpers catalog blurb — the "what am I adding?" hint).
function pickerName(e) {
  const nm = document.createElement("span");
  // Name + badge on a centered flex line; the description (if any) sits below.
  const line = document.createElement("span");
  line.style.cssText = "display:flex;align-items:center;";
  const txt = document.createElement("span");
  txt.textContent = e.label;
  line.appendChild(txt);
  if (e.is_agent) line.appendChild(agentTag(false, e.kind));
  nm.appendChild(line);
  if (e.is_agent && e.description) {
    const d = document.createElement("span");
    d.className = "helper-desc";
    d.textContent = e.description;
    nm.appendChild(d);
  }
  return nm;
}

// Section heading inside a pick-list (People / Helpers).
function pickerSection(title) {
  const s = document.createElement("div");
  s.className = "pick-section";
  s.textContent = title;
  return s;
}

// The instance key is a single AES key shared by all members, used only for
// all-members content (profile photos). It's wrapped to each member's user
// pubkey (server-blind, reusing the thread-key wrap). On boot: adopt our copy if
// granted; bootstrap it if nobody has it yet; and grant it to any member missing
// it (so it propagates as people join). Never used for messages.
async function setupInstanceKey() {
  let r;
  try {
    r = await (await fetch(`/api/instance-key?token=${encodeURIComponent(session.token)}`)).json();
  } catch {
    return;
  }
  if (r.wrapped) {
    try {
      instanceKeyB64 = await unwrapThreadKey(r.wrapped, session.userPriv);
      instanceKey = await importKey(instanceKeyB64);
    } catch {
      return;
    }
    await grantInstanceKeyTo(r.have || []);
  } else if (!(r.have || []).length) {
    const k = await generateKey(); // first member: bootstrap the instance key
    instanceKey = k.key;
    instanceKeyB64 = k.b64;
    await grantInstanceKeyTo([]);
  } else {
    // It exists but we don't hold a copy yet. Nudge any online holder to wrap it to
    // us, then poll briefly to pick up the grant — otherwise we'd be stuck on
    // "Photo syncing…" until a holder next reboots.
    fetch(`/api/instance-key/nudge?token=${encodeURIComponent(session.token)}`, { method: "POST" }).catch(() => {});
    pollForInstanceKey();
  }
}

// After nudging holders, poll for a wrapped instance key; once granted, unwrap it
// and re-render avatars. (The open Edit-profile sheet picks it up on next open.)
async function pollForInstanceKey(tries = 6) {
  for (let i = 0; i < tries && !instanceKey; i++) {
    await new Promise((res) => setTimeout(res, 2500));
    if (instanceKey) return;
    let r;
    try {
      r = await (await fetch(`/api/instance-key?token=${encodeURIComponent(session.token)}`)).json();
    } catch {
      continue;
    }
    if (r.wrapped) {
      try {
        instanceKeyB64 = await unwrapThreadKey(r.wrapped, session.userPriv);
        instanceKey = await importKey(instanceKeyB64);
        await onInstanceKeyReady();
      } catch {}
      return;
    }
  }
}

// Flip the open Edit-profile sheet's photo control from "Photo syncing…" to
// "Change photo" the moment the instance key arrives (live, no reload needed).
function refreshProfilePhotoBtn() {
  const b = document.getElementById("me-photo-btn");
  if (b && instanceKey) {
    b.disabled = false;
    b.textContent = "Change photo";
  }
}

// Wrap the instance key to every roster member not already in `have`.
async function grantInstanceKeyTo(have) {
  if (!instanceKeyB64) return;
  const haveSet = new Set(have);
  const grants = [];
  for (const e of roster) {
    if (!haveSet.has(e.user_id)) {
      grants.push({ user_id: e.user_id, wrapped: await wrapThreadKey(instanceKeyB64, e.public_key) });
    }
  }
  if (grants.length) {
    await fetch("/api/instance-key", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token, grants }),
    });
  }
}

// A member's decrypted profile-photo object URL (instance key), or null.
async function avatarFor(userId) {
  if (avatarURLs[userId]) return avatarURLs[userId];
  const e = roster.find((x) => x.user_id === userId);
  if (!e || !e.avatar || !instanceKey) return null;
  try {
    const buf = new Uint8Array(
      await (await fetch(`/api/blob/${encodeURIComponent(e.avatar)}?token=${encodeURIComponent(session.token)}`)).arrayBuffer()
    );
    const url = URL.createObjectURL(new Blob([await decryptBytes(instanceKey, buf)]));
    avatarURLs[userId] = url;
    return url;
  } catch {
    return null;
  }
}

// A group's decrypted photo object URL (thread key), or null.
async function threadAvatarFor(threadId) {
  const cacheKey = "t:" + threadId;
  if (avatarURLs[cacheKey]) return avatarURLs[cacheKey];
  const t = threads.find((x) => x.id === threadId);
  const key = threadKeys[threadId];
  if (!t || !t.avatar || !key) return null;
  try {
    const buf = new Uint8Array(
      await (await fetch(`/api/blob/${encodeURIComponent(t.avatar)}?token=${encodeURIComponent(session.token)}`)).arrayBuffer()
    );
    const url = URL.createObjectURL(new Blob([await decryptBytes(key, buf)]));
    avatarURLs[cacheKey] = url;
    return url;
  } catch {
    return null;
  }
}

async function loadThreads() {
  const r = await (await fetch(`/api/threads?token=${encodeURIComponent(session.token)}`)).json();
  threads = r.threads || [];
  for (const t of threads) {
    if (!threadKeys[t.id] && t.wrapped) {
      try {
        const b64 = await unwrapThreadKey(t.wrapped, session.userPriv);
        threadKeys[t.id] = await importKey(b64);
        threadKeyB64[t.id] = b64;
      } catch (e) {
        console.error("unwrap thread", t.id, e);
        continue;
      }
    }
    threadName[t.id] = await displayName(t);
    hidden[t.id] = !!t.hidden; // closed chats (server-synced) are dropped from the list
    pinned[t.id] = !!t.pinned; // pinned chats (server-synced) float to the top
    if (t.last_blob && threadKeys[t.id]) {
      try {
        threadPreview[t.id] = previewText(t, await decrypt(threadKeys[t.id], t.last_blob));
      } catch {}
    }
  }
  syncThreadKeysToSW();
}

// Hand the service worker the per-thread keys (+ name/kind) it needs to decrypt
// push payloads. Stored in IndexedDB (the SW can't read localStorage).
function syncThreadKeysToSW() {
  const map = {};
  for (const t of threads) {
    if (threadKeyB64[t.id]) {
      map[t.id] = { key: threadKeyB64[t.id], name: threadName[t.id] || "Chat", kind: t.kind };
    }
  }
  idbSet("threadKeys", map).catch(() => {});
}

// The frontend build this page loaded with (server-injected into the HTML).
const APP_VERSION = (document.querySelector('meta[name="app-version"]') || {}).content || "";

// Whether ordinary members may invite people (server-injected admin setting). Gates
// the invite UI only; the server enforces it regardless.
const USER_INVITES = ((document.querySelector('meta[name="user-invites"]') || {}).content || "") === "1";

// On returning to the app, ask the server for the current build hash; if it shipped
// a newer frontend, reload to pick it up — unless that would clobber an unsent draft.
let updateChecking = false;
async function checkForUpdate() {
  if (!APP_VERSION || updateChecking) return;
  updateChecking = true;
  try {
    const r = await fetch("/api/version", { cache: "no-store" });
    if (r.ok) {
      const v = (await r.json()).version;
      const text = document.getElementById("text");
      if (v && v !== APP_VERSION && !(text && text.value.trim())) location.reload();
    }
  } catch {
  } finally {
    updateChecking = false;
  }
}

// Heartbeat so push is suppressed while the app is open: write a timestamp the SW
// checks, and tell the server this device is active (mutes its other devices).
function startHeartbeat() {
  const beat = () => {
    if (document.visibilityState !== "visible") return;
    idbSet("lastActiveAt", Date.now()).catch(() => {});
    if (ws && ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify({ type: "active" }));
  };
  beat();
  setInterval(beat, 30000);
  document.addEventListener("visibilitychange", beat);
  // Returning to the app (tab/window visible again) → check for a newer build,
  // and catch up on any messages missed while hidden. This is what fixes a tapped
  // notification landing on a stale thread: the socket may still look OPEN (the OS
  // froze it without firing onclose), so a reconnect never fires — but refocus
  // always does, and re-fetches the missed messages.
  document.addEventListener("visibilitychange", () => {
    if (document.visibilityState === "visible") {
      checkForUpdate();
      resyncActive();
    }
  });
}

// A one-line snippet for the chat list: "Name: text" in groups, just text in DMs.
function previewText(t, data) {
  let body = (data.text || "").replace(/\s+/g, " ").trim();
  const atts = data.attachments || [];
  if (!body && atts.length) {
    const n = atts.length;
    if (atts.every((a) => a.type && a.type.startsWith("image/"))) {
      body = n > 1 ? `📷 ${n} photos` : "📷 Photo";
    } else {
      body = n > 1 ? `📎 ${n} files` : "📎 " + ((atts[0] && atts[0].name) || "File");
    }
  }
  return t.kind === "group" && data.name ? `${data.name}: ${body}` : body;
}

// Native (Eleven) local notification: inside the Mac wrapper, hand a decrypted
// preview to the app so it posts a system notification. No-op on the web (there the
// service worker handles push). Suppresses your own messages and the thread you're
// actively reading in a focused window.
function maybeNativeNotify(tid, data, preview) {
  const bridge = window.webkit?.messageHandlers?.lchatNotify;
  if (!bridge) return;
  if (ownMessage(data, myUserId, session.name)) return;
  if (tid === activeId && document.hasFocus()) return;
  try {
    bridge.postMessage({ title: threadName[tid] || "New message", body: preview, thread: tid });
  } catch (e) {}
}

async function displayName(t) {
  if (t.kind === "self") {
    // A self thread may be a mini-app: its app id rides encrypted in name_blob
    // (the server can't tell a todo from a poll from plain "Notes"). Decrypt to
    // find out which app to render; a bare self thread is "Notes".
    if (t.name_blob && threadKeys[t.id]) {
      try {
        const d = await decrypt(threadKeys[t.id], t.name_blob);
        if (d && d.app) {
          threadApp[t.id] = d.app;
          const a = appByName(d.app);
          return a ? a.title || a.name : d.app;
        }
      } catch {}
    }
    return "Notes";
  }
  if (t.kind === "dm") {
    const other = (t.members || []).find((id) => id !== myUserId);
    return rosterLabel(other);
  }
  // group: an explicit name is encrypted in name_blob under the thread key;
  // with no name (or if it won't decrypt), fall back to the member names —
  // "Paul, Ciara & Luan", collapsing to "Paul, Ciara & 24 more" past three.
  const fallback = autoGroupTitle((t.members || []).filter((id) => id !== myUserId).map(rosterLabel));
  if (t.name_blob && threadKeys[t.id]) {
    try {
      return (await decrypt(threadKeys[t.id], t.name_blob)).name || fallback;
    } catch {
      return fallback;
    }
  }
  return fallback;
}

// threadName[] is cached from the roster labels available at load time. Those
// names are encrypted under the instance key, so a new joiner who receives the
// key late (or anyone getting a live label update) has stale titles. Re-derive
// them from the current roster labels.
async function recomputeThreadNames() {
  await Promise.all(threads.map(async (t) => (threadName[t.id] = await displayName(t))));
}

// Recompute titles and repaint everywhere a name shows — the chat list, the open
// thread header, and the service worker's notification titles. For use after the
// app shell exists (post-boot: the key arriving, or a live label event).
async function refreshNamesUI() {
  await recomputeThreadNames();
  renderThreadList();
  if (activeId) {
    const el = document.getElementById("thread-title");
    if (el) el.textContent = threadName[activeId] || "Chat";
  }
  syncThreadKeysToSW();
}

// The instance key just became available AFTER the app shell was up — a new
// joiner received it late (via poll, or a holder granting it over the socket).
// Everything gated on the key can now run: decrypt others' names, publish our
// own (so the people we're talking to stop seeing "Someone"), and repaint.
async function onInstanceKeyReady() {
  if (!instanceKey) return;
  await decryptRosterLabels();
  await publishMyLabel();
  await refreshNamesUI();
  refreshAvatars();
  refreshProfilePhotoBtn();
}

// ---- shell --------------------------------------------------------------

function renderApp() {
  app.innerHTML = "";
  app.appendChild(tpl("app-tpl"));

  document.getElementById("new-chat").onclick = showNewChat;
  document.getElementById("back-btn").onclick = showList;

  // Filter the chat list as you type (name match only; never sent anywhere).
  const filter = document.getElementById("chat-filter");
  if (filter)
    filter.oninput = () => {
      chatFilter = filter.value.trim().toLowerCase();
      renderThreadList();
    };

  // Kebab menu (beside ＋): add device / rename / leave.
  const menu = document.getElementById("menu");
  const menuBtn = document.getElementById("menu-btn");
  const closeMenu = () => menu.classList.add("hidden");
  menuBtn.onclick = (e) => {
    e.stopPropagation();
    if (nativeMenu) return openNativeMenu(menu, menuBtn); // native NSMenu on the Mac app
    menu.classList.toggle("hidden");
  };
  document.addEventListener("click", (e) => {
    if (e.target !== menuBtn && !menu.contains(e.target)) closeMenu();
  });
  const wireItem = (id, fn) =>
    (document.getElementById(id).onclick = () => {
      closeMenu();
      fn();
    });
  wireItem("menu-theme", showThemePicker);
  wireItem("menu-add-device", addDevice);
  wireItem("menu-rename", editProfile);
  wireItem("menu-leave", leave);

  // Chat engine switch: the app feed is the default; this flips a device to
  // the original feed (and back) and reloads. The label reflects the state.
  const engineItem = document.getElementById("menu-original-chat");
  if (engineItem) {
    engineItem.textContent = useOriginalChat ? "Use new chat" : "Use original chat";
    engineItem.onclick = () => {
      if (useOriginalChat) localStorage.removeItem("lchat-original-chat");
      else localStorage.setItem("lchat-original-chat", "1");
      location.reload();
    };
  }
  // The subtle mode indicator: on the original feed, the composer placeholder
  // says so — visible exactly where you type, no extra chrome.
  if (useOriginalChat) {
    const composerText = document.getElementById("text");
    if (composerText) composerText.placeholder = "Message (original chat)";
  }

  // Notifications toggle (hidden where push isn't usable, e.g. iOS before install).
  const notif = document.getElementById("menu-notif");
  const refreshNotif = async () => {
    if (!pushAvailable()) {
      notif.style.display = "none";
      return;
    }
    notif.textContent =
      pushEnabled() && (await isSubscribed()) ? "Turn off notifications" : "Turn on notifications";
  };
  refreshNotif();
  notif.onclick = async () => {
    closeMenu();
    if (pushDenied()) {
      alert("Notifications are blocked for this site in your browser settings.");
      return;
    }
    if (pushEnabled() && (await isSubscribed())) await unsubscribePush();
    else await subscribePush(session);
    refreshNotif();
  };

  // "Me" avatar (top-left) → edit profile.
  paintAvatar(document.getElementById("me-avatar"), session.name, () => avatarFor(myUserId));
  document.getElementById("me-btn").onclick = editProfile;

  // Per-thread kebab (thread header): rename group / view members.
  const tmenu = document.getElementById("thread-menu");
  const tmenuBtn = document.getElementById("thread-menu-btn");
  const closeTMenu = () => tmenu.classList.add("hidden");
  tmenuBtn.onclick = (e) => {
    e.stopPropagation();
    if (nativeMenu) return openNativeMenu(tmenu, tmenuBtn); // native NSMenu on the Mac app
    tmenu.classList.toggle("hidden");
  };
  document.addEventListener("click", (e) => {
    if (e.target !== tmenuBtn && !tmenu.contains(e.target)) closeTMenu();
  });
  document.getElementById("thread-add").onclick = () => {
    closeTMenu();
    addPeople();
  };
  document.getElementById("thread-edit").onclick = () => {
    closeTMenu();
    editGroup();
  };
  document.getElementById("thread-members").onclick = () => {
    closeTMenu();
    showMembers();
  };
  document.getElementById("thread-pin").onclick = () => {
    closeTMenu();
    togglePin();
  };
  document.getElementById("thread-close").onclick = () => {
    closeTMenu();
    closeChat();
  };
  document.getElementById("thread-leave").onclick = () => {
    closeTMenu();
    leaveGroup();
  };

  const text = document.getElementById("text");
  const sendBtn = document.getElementById("send-btn");
  const composer = document.getElementById("composer");
  // Touch: while the keyboard is up the composer sits above it, so the home-indicator
  // safe-area inset below would just be dead space — drop it while focused.
  text.addEventListener("focus", () => composer.classList.add("editing"));
  text.addEventListener("blur", () => composer.classList.remove("editing"));
  // Tapping the conversation dismisses the keyboard (it otherwise stays up across sends).
  const feedForBlur = document.getElementById("feed");
  if (feedForBlur)
    feedForBlur.addEventListener("pointerdown", () => {
      if (document.activeElement === text) text.blur();
    });
  // Keep the feed pinned to the bottom when its viewport resizes. The stack
  // below it — autogrowing textarea, :emoji/@mention typeahead, reply/edit
  // banners, the keyboard inset — sits in normal flow, so any of it growing
  // shrinks the feed *without firing a scroll event*, leaving the chat wedged
  // not-quite-at-bottom while you type. `feedAtBottom` is refreshed on scroll,
  // so at resize time it reflects where the user was before the change; the
  // re-pin fires its own scroll event, which keeps the flag true.
  if (feedForBlur) {
    feedForBlur.addEventListener(
      "scroll",
      () => {
        feedAtBottom = feedForBlur.scrollHeight - feedForBlur.scrollTop - feedForBlur.clientHeight < 80;
      },
      { passive: true },
    );
    new ResizeObserver(() => {
      if (!feedAtBottom) return;
      feedForBlur.scrollTop = feedForBlur.scrollHeight;
      // WebKit restores the pre-resize scroll position *after* observers run,
      // undoing the line above (Chrome doesn't). Re-assert on the next frame,
      // once its restoration has happened — unconditionally: the was-at-bottom
      // decision was made above, and the restoration's own scroll event may
      // have already pushed the gap past the threshold (e.g. the 216px
      // typeahead), flipping feedAtBottom false. A user can't scroll within
      // the same frame, so this never fights a real scroll-away.
      requestAnimationFrame(() => {
        feedForBlur.scrollTop = feedForBlur.scrollHeight;
      });
    }).observe(feedForBlur);
  }
  // A tap on the composer's own blank padding must never close the keyboard.
  // The .send-btn::after hit extension is clipped by the field's overflow:hidden,
  // so the gutter just right of Send falls through to here — treat a near-miss
  // at Send's height as a send; anything else only keeps focus where it is.
  composer.addEventListener("pointerdown", (e) => {
    if (e.target !== composer) return;
    e.preventDefault(); // don't blur the field
    if (sendBtn.hidden || sendBtn.disabled) return;
    const r = sendBtn.getBoundingClientRect();
    if (e.clientX >= r.left - 8 && Math.abs(e.clientY - (r.top + r.height / 2)) <= r.height) {
      sendBtn.click();
    }
  });
  text.addEventListener("input", () => {
    updateSendVisibility();
    // Autogrow, keeping the feed pinned. The height:auto + scrollHeight-read
    // dance forces an intermediate layout with a *shorter* textarea — the feed
    // is momentarily taller there, and WebKit clamps its scrollTop down during
    // that layout (every keystroke), which is what used to strand the chat a
    // line short of the bottom while typing. Judge "was at bottom" before the
    // dance, re-pin after: the last write in the turn wins.
    const feedEl = document.getElementById("feed");
    const atBottom = feedEl && feedEl.scrollHeight - feedEl.scrollTop - feedEl.clientHeight < 80;
    text.style.height = "auto";
    text.style.height = Math.min(text.scrollHeight, 140) + "px";
    if (atBottom) feedEl.scrollTop = feedEl.scrollHeight;
    // A "/command" in progress is private — don't announce typing for it.
    if (text.value.trim() && text.value[0] !== "/") noteTyping();
    else stopTyping();
    updateTypeahead(); // :emoji / @mention autocomplete
  });
  text.addEventListener("keydown", (e) => {
    // The typeahead grabs the nav keys first when it's open.
    if (typeahead) {
      if (e.key === "ArrowDown") return e.preventDefault(), moveTypeahead(1);
      if (e.key === "ArrowUp") return e.preventDefault(), moveTypeahead(-1);
      if (e.key === "Enter" || e.key === "Tab") return e.preventDefault(), acceptTypeahead();
      if (e.key === "Escape") return e.preventDefault(), closeTypeahead();
    }
    if (e.key === "Enter" && shouldSend(e, isCoarse)) {
      e.preventDefault();
      composer.requestSubmit();
    }
    // ↑ on an empty composer edits your most recent still-editable message (à la
    // iMessage/Slack). Only when empty so it doesn't fight cursor movement.
    if (e.key === "ArrowUp" && editing == null && text.value === "") {
      const id = lastEditableMine();
      if (id != null) {
        e.preventDefault();
        startEdit(id);
      }
    }
    // ↓ undoes an accidental ↑-to-edit: only when nothing was typed (still the
    // original message) and there's no line below the cursor to navigate to.
    if (e.key === "ArrowDown" && editing != null) {
      const original = msgData[editing]?.data?.text ?? "";
      const afterCursor = text.value.slice(text.selectionEnd);
      if (text.value === original && !afterCursor.includes("\n")) {
        e.preventDefault();
        cancelEdit();
      }
    }
  });
  // Caret moves (click / arrows) can enter or leave a token too — re-check.
  text.addEventListener("keyup", (e) => {
    if (["ArrowLeft", "ArrowRight", "Home", "End"].includes(e.key)) updateTypeahead();
  });
  text.addEventListener("click", () => updateTypeahead());
  text.addEventListener("blur", () => setTimeout(closeTypeahead, 100)); // let a tap land first
  composer.onsubmit = (e) => {
    e.preventDefault();
    if (!sendMessage(text.value)) return; // still uploading — keep what's typed
    stopTyping(); // sending means you've stopped typing this message
    text.value = "";
    text.style.height = "auto";
    sendBtn.hidden = true;
    closeTypeahead();
    if (isCoarse) text.focus(); // keep the on-screen keyboard up after sending
  };

  // Keyboard shortcuts: cmd-T opens message menu, cmd-R starts quick reply.
  // When the menu is open, number keys trigger reactions or actions.
  let reactionSheetKeyListener = null;

  function getLatestMessage(othersOnly = false) {
    const feed = document.getElementById("feed");
    if (!feed) return null;
    const messages = feed.querySelectorAll(".msg");
    if (!messages.length) return null;
    // Find the latest message, optionally filtering to exclude own messages
    for (let i = messages.length - 1; i >= 0; i--) {
      const msgId = messages[i].dataset.id;
      if (!msgId) continue;
      if (othersOnly && msgData[msgId]?.mine) continue;
      return { id: msgId, el: messages[i] };
    }
    return null;
  }

  function attachReactionSheetKeyHandler(msgId, wrap) {
    // Wait a tick for the sheet to be in the DOM
    setTimeout(() => {
      const sheet = document.querySelector(".msg-sheet");
      if (!sheet) return;

      if (reactionSheetKeyListener) {
        document.removeEventListener("keydown", reactionSheetKeyListener, true);
        reactionSheetKeyListener = null;
      }

      reactionSheetKeyListener = (e) => {
        const num = parseInt(e.key, 10);
        if (isNaN(num) || num < 1 || num > 6) return;

        e.preventDefault();
        e.stopImmediatePropagation();
        const emoji = REACTIONS[num - 1];
        if (emoji) {
          toggleReaction(msgId, emoji);
          const currentSheet = document.querySelector(".msg-sheet");
          if (currentSheet) currentSheet.remove();
          wrap.style.visibility = "";
          document.removeEventListener("keydown", reactionSheetKeyListener, true);
          reactionSheetKeyListener = null;
        }
      };

      // Attach to document with capture, but also to the sheet itself
      document.addEventListener("keydown", reactionSheetKeyListener, true);
      sheet.addEventListener("keydown", reactionSheetKeyListener);
    }, 0);
  }

  document.addEventListener("keydown", (e) => {
    // Cmd/Ctrl+T: open message menu on latest message from someone else
    if ((e.metaKey || e.ctrlKey) && e.key === "t" && !text.value) {
      e.preventDefault();
      const msg = getLatestMessage(true); // othersOnly=true
      if (msg) {
        openMessageSheet(msg.id, msg.el);
        attachReactionSheetKeyHandler(msg.id, msg.el);
      }
    }
    // Cmd/Ctrl+R: start reply to latest message (including own)
    if ((e.metaKey || e.ctrlKey) && e.key === "r" && !text.value) {
      e.preventDefault();
      const msg = getLatestMessage(false); // othersOnly=false (all messages)
      if (msg && msgData[msg.id]?.replyMeta) {
        startReply(msgData[msg.id].replyMeta);
      }
    }
  });

  // Attachments: pick / drag-drop / paste an image into the open thread.
  const fileInput = document.getElementById("file-input");
  document.getElementById("attach-btn").onclick = () => fileInput.click();
  fileInput.onchange = () => {
    for (const f of fileInput.files) addAttachment(f);
    fileInput.value = "";
  };
  const pane = document.getElementById("thread-view");
  const dropOverlay = document.getElementById("drop-overlay");
  // The native macOS wrapper (Eleven) intercepts Finder file-drops itself — a
  // WKWebView doesn't hand the page the dropped files on macOS. Merely *registering*
  // a web drop handler here makes WebKit claim the drop, bypassing the native path,
  // so nothing uploads. Skip the web drop listeners in the native app (html.native).
  if (!document.documentElement.classList.contains("native")) {
    pane.addEventListener("dragover", (e) => {
      e.preventDefault();
      if (dropOverlay) dropOverlay.classList.remove("hidden");
    });
    pane.addEventListener("dragleave", (e) => {
      // Hide only when the cursor truly leaves the pane — dragleave also fires when
      // crossing onto a child element, so check relatedTarget.
      if (dropOverlay && !pane.contains(e.relatedTarget)) dropOverlay.classList.add("hidden");
    });
    pane.addEventListener("drop", (e) => {
      e.preventDefault();
      if (dropOverlay) dropOverlay.classList.add("hidden");
      for (const f of e.dataTransfer.files || []) addAttachment(f);
    });
  }
  text.addEventListener("paste", (e) => {
    const item = [...(e.clipboardData?.items || [])].find((i) => i.type.startsWith("image/"));
    if (item) {
      addAttachment(item.getAsFile());
      return;
    }
    const textItem = [...(e.clipboardData?.items || [])].find((i) => i.type === "text/plain");
    if (textItem) {
      const start = text.selectionStart;
      const beforeCursor = text.value.substring(0, start);
      const currentLine = beforeCursor.split("\n").pop();
      if (/^>\s*$/.test(currentLine)) {
        e.preventDefault();
        textItem.getAsString((pastedText) => {
          const blockquoted = pastedText.split("\n").map((line, i) => i === 0 ? line : "> " + line).join("\n");
          const end = text.selectionEnd;
          const before = text.value.substring(0, start);
          const after = text.value.substring(end);
          text.value = before + blockquoted + after;
          text.selectionStart = text.selectionEnd = start + blockquoted.length;
          text.dispatchEvent(new Event("input", { bubbles: true }));
        });
      }
    }
  });

  renderThreadList();
  // Embed mode opens its one thread explicitly (bootEmbed); don't auto-pick here.
  if (embed) return Promise.resolve();
  // Choose the thread to land in, in priority order: a tapped-notification
  // deep-link (#thread=), the one we were last in (so a refresh reloads where you
  // were), else — desktop only — the first visible chat. Returns the open promise
  // so boot() can drop the loading cover once the feed is in place (no jump).
  const deep = initialThreadId();
  let target = null;
  // A fresh join (set by the join flow) wins — land straight in that new chat.
  const justJoined = localStorage.getItem("lchat_open_thread");
  if (justJoined) localStorage.removeItem("lchat_open_thread");
  if (justJoined && threads.some((t) => t.id === justJoined)) {
    target = justJoined;
  } else if (deep && threads.some((t) => t.id === deep)) {
    history.replaceState(null, "", location.pathname + location.search); // consume the deep link
    target = deep;
  } else {
    const saved = localStorage.getItem(ACTIVE_KEY);
    if (saved && threads.some((t) => t.id === saved) && !hidden[saved]) target = saved;
    else if (!isCoarse) target = (threads.find((t) => !hidden[t.id]) || {}).id || null;
  }
  return target ? openThread(target) : Promise.resolve();
}

// The thread id from a deep-link fragment (#thread=<id>), or null. Kept in the
// fragment (not a query) so it never reaches the server — see sw.js.
function initialThreadId() {
  const m = /(?:^|[#&])thread=([^&]+)/.exec(location.hash || "");
  return m ? decodeURIComponent(m[1]) : null;
}

// Open a thread by id, tolerating one we haven't loaded yet (e.g. a notification
// for a thread created while this tab was asleep). Used by the SW deep-link.
async function openThreadById(id) {
  if (!threads.some((t) => t.id === id)) {
    await loadThreads();
    renderThreadList();
  }
  if (threads.some((t) => t.id === id)) openThread(id);
}

function renderThreadList() {
  const list = document.getElementById("thread-list");
  if (!list) return;
  list.innerHTML = "";
  // The search box only earns its space once there's a list to filter.
  const search = document.getElementById("chat-search");
  if (search) search.classList.toggle("hidden", !threads.length);
  if (!threads.length) {
    const empty = document.createElement("p");
    empty.className = "thread-empty-note";
    empty.textContent = "No chats yet. Tap the compose button to start one.";
    list.appendChild(empty);
    return;
  }
  // A search reveals everything that matches (so a closed chat can be found and
  // reopened); the default list hides closed chats and floats pinned ones to the
  // top (bumpThread keeps recency order within each of the two bands).
  const shown = chatFilter
    ? threads.filter((t) => (threadName[t.id] || "").toLowerCase().includes(chatFilter))
    : pinnedFirst(threads.filter((t) => !hidden[t.id]), (t) => pinned[t.id]);
  if (!shown.length) {
    const empty = document.createElement("p");
    empty.className = "thread-empty-note";
    empty.textContent = "No chats match your search.";
    list.appendChild(empty);
    return;
  }
  for (const t of shown) {
    const row = document.createElement("button");
    row.className = "thread-row" + (t.id === activeId ? " active" : "");
    row.dataset.id = t.id; // lets prebuildVisibleThreads map a visible row to its thread

    // DM/self rows show the person's profile photo; groups use initials (group
    // photos are thread-scoped — phase 2). An app-thread shows the app's glyph.
    const appName = threadApp[t.id];
    if (appName) {
      const app = appByName(appName);
      const av = document.createElement("span");
      av.className = "avatar app-avatar";
      av.textContent = (app && app.glyph) || "▦";
      row.appendChild(av);
    } else {
      let loader = null;
      if (t.kind === "group") loader = () => threadAvatarFor(t.id);
      else {
        const u = t.kind === "self" ? myUserId : (t.members || []).find((id) => id !== myUserId);
        loader = () => avatarFor(u);
      }
      row.appendChild(avatarEl(threadName[t.id] || "?", loader));
    }

    const body = document.createElement("span");
    body.className = "thread-row-body";
    const name = document.createElement("span");
    name.className = "thread-row-name";
    // Text in its own span so it keeps ellipsis-truncating while the row is a
    // flex line (which vertically centers the name with any badge).
    const nameText = document.createElement("span");
    nameText.className = "thread-row-name-text";
    nameText.textContent = threadName[t.id] || "Chat";
    name.appendChild(nameText);
    // Badge a DM whose other member is a helper, so the chat index shows AI/BOT
    // like the picker and message senders do (muted — it repeats per row).
    if (t.kind === "dm") {
      const other = (t.members || []).find((id) => id !== myUserId);
      const e = roster.find((x) => x.user_id === other);
      if (e && e.is_agent) name.appendChild(agentTag(true, e.kind));
    }
    body.appendChild(name);
    if (appName) {
      const badge = document.createElement("span");
      badge.className = "app-badge";
      badge.textContent = "app";
      name.appendChild(badge);
    }
    if (threadPreview[t.id]) {
      const prev = document.createElement("span");
      prev.className = "thread-row-preview";
      prev.textContent = threadPreview[t.id];
      body.appendChild(prev);
    }
    row.appendChild(body);

    const meta = document.createElement("span");
    meta.className = "thread-row-meta";
    const time = document.createElement("span");
    time.className = "thread-row-time";
    time.textContent = relTime(t.last_at);
    meta.appendChild(time);
    if (pinned[t.id]) {
      const pin = document.createElement("span");
      pin.className = "thread-row-pin";
      pin.innerHTML = ICON_PIN; // static in-code SVG (safe)
      meta.appendChild(pin);
    }
    const dot = document.createElement("span");
    dot.className = "unread-dot" + (unread[t.id] ? " on" : "");
    meta.appendChild(dot);
    row.appendChild(meta);

    row.onclick = () => openThread(t.id);
    list.appendChild(row);
  }
}

// A compact "last activity" label: time today, "Yesterday", a weekday this week,
// else a short date.
function relTime(sec) {
  if (!sec) return "";
  const d = new Date(sec * 1000);
  const now = new Date();
  if (d.toDateString() === now.toDateString()) {
    return d.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
  }
  const y = new Date(now);
  y.setDate(now.getDate() - 1);
  if (d.toDateString() === y.toDateString()) return "Yesterday";
  if ((now - d) / 86400000 < 7) return d.toLocaleDateString([], { weekday: "short" });
  return d.toLocaleDateString([], { day: "2-digit", month: "2-digit" });
}

// ---- time separators + sender-name collapse (feed grouping) -------------

function formatTime(ms) {
  return new Date(ms).toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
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

// Nearest .msg sibling above `el`, skipping any .time-sep between messages.
function prevMsgOf(el) {
  let p = el && el.previousElementSibling;
  while (p && !p.classList.contains("msg")) p = p.previousElementSibling;
  return p;
}

// Nearest .msg sibling below `el`, skipping any .time-sep between messages.
function nextMsgOf(el) {
  let n = el && el.nextElementSibling;
  while (n && !n.classList.contains("msg")) n = n.nextElementSibling;
  return n;
}

// Ensure the right separator (or none) sits before `el`, based on the gap to the
// previous message. `el.dataset.t` is the message time (ms). The feed only grows
// at the bottom here (no history paging), so refreshing the appended message is
// enough.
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
    show = true; // the oldest message always opens with a dated separator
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

// Collapse repeated sender names: a "them" message shows its name only when the
// sender differs from the message above, or a separator precedes it — so a run
// from one person is labelled once. Call after refreshSeparator (it reads whether
// a .time-sep now sits directly above).
function refreshSenderName(el) {
  const prevSib = el.previousElementSibling;
  const afterSeparator = !!prevSib && prevSib.classList.contains("time-sep");
  const prev = prevMsgOf(el);
  const sameSender = !!prev && prev.dataset.sender === el.dataset.sender;
  // Continuation of a same-sender run (no separator between) → tighter top gap
  // (.cont), so quick-succession messages aren't spaced like separate bursts.
  el.classList.toggle("cont", sameSender && !afterSeparator);
  const name = el.querySelector(":scope > .name");
  if (name) name.style.display = !afterSeparator && sameSender ? "none" : "";
}

function showList() {
  document.getElementById("tt").classList.remove("show-thread");
  // Back to the list is the state to restore on refresh (mobile), not the thread.
  localStorage.removeItem(ACTIVE_KEY);
}

// Header avatar: a group's photo, or the DM/self person's profile photo.
function paintHeaderAvatar(id) {
  const el = document.getElementById("thread-avatar");
  if (!el) return;
  const t = threads.find((x) => x.id === id);
  let loader;
  if (t && t.kind === "group") loader = () => threadAvatarFor(id);
  else {
    const u = t && t.kind === "self" ? myUserId : t && (t.members || []).find((x) => x !== myUserId);
    loader = () => avatarFor(u);
  }
  // Tap the header avatar to see the full (400px) photo in a lightbox — only
  // when there is one; an initials placeholder isn't clickable.
  el.onclick = null;
  el.classList.remove("zoomable");
  paintAvatar(el, threadName[id] || "?", loader).then((url) => {
    if (url) {
      el.classList.add("zoomable");
      el.onclick = () => openLightbox(url, el);
    }
  });
}

// Re-paint avatars across the UI (after a live avatar-change event).
function refreshAvatars() {
  renderThreadList();
  const me = document.getElementById("me-avatar");
  if (me) paintAvatar(me, session.name, () => avatarFor(myUserId));
  if (activeId) paintHeaderAvatar(activeId);
}

let openSeq = 0; // bumped each openThread so a slow history load bails if you switch away

// Whether the user's last real scroll left the feed at (or within 80px of) the
// bottom. Content growth fires no scroll event, so after messages arrive while
// rendering is suspended (parked native webview, hidden PWA tab) this still says
// "was at the bottom" — where an instantaneous gap check would misread the grown
// gap as "scrolled up into history". Maintained by the feed scroll listener
// (renderApp); every deliberate pin sets it true. Feeds open pinned, so it
// starts true.
let feedAtBottom = true;

// Per-thread rendered-feed cache. Switching chats used to clear #feed and
// re-fetch every time, which flashed empty for the network round-trip and reset
// the scroll. Instead we keep each opened thread's message nodes alive: when you
// leave a thread its nodes are parked in a DocumentFragment (images stay decoded,
// listeners intact) and its scroll offset saved; re-opening re-attaches them
// instantly, then catches up in the background. Each entry also owns the state
// maps that index its nodes; the module globals alias the open entry's maps.
const feedCache = {}; // threadId -> cache entry (see newFeedCache)

function newFeedCache() {
  return {
    nodes: null, // parked message nodes while this thread isn't the open one
    scrollTop: null, // saved scroll offset (null → pin to bottom on first show)
    loaded: false, // has the initial history load completed at least once?
    msgEls: {},
    msgData: {},
    replyCounts: {},
    replyCountEls: {},
    myReactions: new Set(),
  };
}

// Re-point the active-thread globals at a cache entry's state.
function bindThreadState(c) {
  msgEls = c.msgEls;
  msgData = c.msgData;
  replyCounts = c.replyCounts;
  replyCountEls = c.replyCountEls;
  myReactions = c.myReactions;
}

// Detach the open thread's nodes into its cache entry (kept alive in a fragment)
// and remember where it was scrolled, so another thread can take the #feed slot.
function stashFeed(id) {
  const c = feedCache[id];
  const feed = document.getElementById("feed");
  if (!c || !feed) return;
  c.scrollTop = feed.scrollTop;
  const frag = document.createDocumentFragment();
  while (feed.firstChild) frag.appendChild(feed.firstChild);
  c.nodes = frag;
}

// Per-thread full-pane app cache — the app-thread analogue of feedCache. A chat-app
// or personal-app thread renders full-pane into #app-pane; opening one used to wipe
// the pane and re-fetch + re-fold its whole history before anything painted, so
// every open flashed blank for the network round-trip (the "rebuilt/reduced every
// time" regression). Instead we park each opened app-thread's rendered root when you
// leave, and on return re-attach it and reconcile from the already-folded state —
// which live WS keeps current even for backgrounded threads — so the reopen is
// instant, then a background catch-up folds anything missed while the socket was down.
const appPaneCache = {}; // threadId -> { root, scrollTop, loaded }

// Detach the open app-thread's rendered root into its cache entry (saving the feed's
// scroll offset, which detaching would otherwise zero) so another thread can take the
// #app-pane slot. No-op unless the outgoing thread was a loaded app-thread — a normal
// chat leaves #app-pane empty.
function stashAppPane(id) {
  // The interface pane is re-rendered on open (not parked), so clear it here — a
  // normal chat opened next relies on #interface-pane:empty to hide/full-width.
  const iface = document.getElementById("interface-pane");
  if (iface) iface.textContent = "";
  const pane = document.getElementById("app-pane");
  const entry = appPaneCache[id];
  if (!pane || !entry) return;
  const root = pane.firstElementChild;
  if (!root) return;
  const feed = root.querySelector(".chatapp-feed");
  entry.scrollTop = feed ? feed.scrollTop : pane.scrollTop;
  entry.root = root;
  root.remove();
}

// Paint the thread header (title, member-count subtitle, kebab). Separate from
// openThread so membership changes (add/remove people) can refresh it in place —
// openThread now early-returns for the already-open thread (feed cache), so it
// can't be reused to re-render the header.
function paintThreadHeader(id) {
  const t = threads.find((x) => x.id === id);
  const isGroup = t && t.kind === "group";
  document.getElementById("thread-title").textContent = threadName[id] || "Chat";
  const sub = document.getElementById("thread-sub");
  // Count people, deterministic bots, and AI agents separately (roster is_agent
  // + kind), so the subtitle reads "2 members, 2 bots, 1 AI agent" — mirroring
  // the BOT/AI badges rather than lumping helpers in as members.
  const members = t ? t.members || [] : [];
  let bots = 0;
  let agents = 0;
  for (const id of members) {
    const e = roster.find((x) => x.user_id === id);
    if (!e || !e.is_agent) continue;
    if (e.kind === "ai") agents++;
    else bots++;
  }
  sub.textContent = isGroup ? memberCountLabel(members.length - bots - agents, bots, agents) : "";
  sub.onclick = isGroup ? () => showMembers() : null; // tap "N members" → member list
  sub.style.cursor = isGroup ? "pointer" : "";
  // The kebab is always available (every chat can be closed); the group-only
  // items (add / edit / members / leave) show only for groups.
  document.getElementById("thread-menu-wrap").style.display = "";
  for (const gid of ["thread-add", "thread-edit", "thread-members", "thread-leave"]) {
    const el = document.getElementById(gid);
    if (el) el.style.display = isGroup ? "" : "none";
  }
  document.getElementById("thread-pin").textContent = pinned[id] ? "Unpin chat" : "Pin chat";
  paintViewToggle(id);
  paintHeaderAvatar(id);
}

// The [Chat | Split | Interface] view toggle sits beside the kebab, but ONLY for
// app-threads. Chat = the conversation; Split = both side by side (desktop only —
// there's no room to split on mobile); Interface = the app's interactive UI (its
// glyph, ⏰ for Reminders). Seed of a fuller view picker (a dropdown) later.
function paintViewToggle(id) {
  const head = document.querySelector(".thread-head");
  const menuWrap = document.getElementById("thread-menu-wrap");
  let toggle = document.getElementById("view-toggle");
  const owner = threadApp[id];
  // Only a companion app-thread has more than one view to switch between; a
  // takeover app (no chatMessage) owns the whole surface, so it gets no toggle.
  if (!owner || !head || !appWantsChatView(owner)) {
    if (toggle) toggle.remove();
    return;
  }
  if (!toggle) {
    toggle = document.createElement("div");
    toggle.id = "view-toggle";
    toggle.className = "view-toggle";
    toggle.setAttribute("role", "group");
    toggle.setAttribute("aria-label", "View");
    head.insertBefore(toggle, menuWrap);
  }
  const view = appThreadView[id] || "split";
  const glyph = (appByName(owner) || {}).glyph || "▦";
  // On a narrow layout there's no split — it collapses to Chat, so Chat reads as
  // active and the (desktop-only) Split button is hidden.
  const narrow = matchMedia("(max-width: 720px)").matches;
  const active = narrow && view === "split" ? "chat" : view;
  toggle.textContent = "";
  const mk = (v, label, sym, splitOnly) => {
    const b = document.createElement("button");
    b.type = "button";
    b.className = "view-toggle-btn" + (v === active ? " active" : "") + (splitOnly ? " split-only" : "");
    b.title = label;
    b.setAttribute("aria-label", label);
    b.setAttribute("aria-pressed", String(v === active));
    b.textContent = sym;
    b.onclick = () => setAppThreadView(id, v);
    return b;
  };
  toggle.append(mk("chat", "Chat", "💬", false), mk("split", "Split", "◫", true), mk("interface", "Interface", glyph, false));
}

// Switch an app-thread's view (chat | split | interface). Both panes are already
// mounted, so this only flips the layout — instant, no re-render or re-fetch.
function setAppThreadView(id, view) {
  const cur = appThreadView[id] || "split";
  if (cur === view || !threadApp[id]) return;
  appThreadView[id] = view;
  applyAppThreadView(id);
  paintViewToggle(id);
}

async function openThread(id) {
  // Re-tapping the thread that's already open must not rebuild it — just reveal
  // the pane (mobile navigates list → thread). No flash, no wiped draft.
  if (id === activeId) {
    document.getElementById("tt").classList.add("show-thread");
    if (!isCoarse) document.getElementById("text").focus();
    return;
  }
  stopTyping(); // stop beating into the thread we're leaving
  resetTyping(); // clear any "X is typing…" carried over from another thread
  if (activeId) {
    stashFeed(activeId); // park the outgoing thread's feed before the swap
    stashAppPane(activeId); // and its full-pane app root, if it was an app-thread
  }

  const myOpen = ++openSeq;
  activeId = id;
  localStorage.setItem(ACTIVE_KEY, id); // remember where we are, to restore on refresh
  unread[id] = false;
  // Opening a closed chat reopens it (locally + server, synced to your devices).
  if (hidden[id]) {
    hidden[id] = false;
    fetch(`/api/threads/${encodeURIComponent(id)}/hidden`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token, hidden: false }),
    }).catch(() => {});
  }
  document.getElementById("thread-empty").classList.add("hidden");
  document.getElementById("thread-view").classList.remove("hidden");
  applyAppThreadView(id); // set/clear the split's .iface class for this thread (never let it linger)
  paintThreadHeader(id);
  // A pending DM (invitee not joined yet) shows a waiting-to-join banner with the
  // share link; a normal chat clears any stale banner.
  updatePendingBanner(threads.find((x) => x.id === id));
  document.getElementById("tt").classList.add("show-thread");
  renderThreadList();

  // A personal app-thread (chat or interface view) or a chat-app thread renders
  // full-pane (no original feed / composer). An app-thread defaults to its chat
  // view — a DM with its bot — with the header toggle switching to the interface view.
  const renderApp = renderAppFor(id);
  if (renderApp) {
    await openAppThreadView(id, myOpen, renderApp, threadApp[id] || null);
    return;
  }
  setAppThreadMode(false); // a normal chat: restore feed + composer

  // The composer is never carried between threads: a staged photo is encrypted to
  // the old thread's key, and a half-typed line belongs to the thread you left.
  clearPending();
  cancelEdit();
  cancelReply();
  const composerText = document.getElementById("text");
  if (composerText) {
    composerText.value = "";
    composerText.dispatchEvent(new Event("input"));
  }

  const feed = document.getElementById("feed");
  const cached = feedCache[id];
  if (cached && cached.loaded) {
    // Instant restore: re-attach the parked nodes, no fetch, no flash, scroll kept.
    bindThreadState(cached);
    feed.innerHTML = "";
    if (cached.nodes) feed.appendChild(cached.nodes);
    cached.nodes = null;
    feed.scrollTop = cached.scrollTop != null ? cached.scrollTop : feed.scrollHeight;
    // Judge at-bottom from the restored offset right away — the scroll event the
    // assignment fires is async, so without this the *previous* thread's flag
    // could leak into this thread's catch-up pin decision below.
    feedAtBottom = feed.scrollHeight - feed.scrollTop - feed.clientHeight < 80;
    if (!isCoarse) composerText.focus();
    renderActiveSurfaces(); // repaint shared-app panels for THIS thread — #app-surface is one
    // persistent element reused across threads, so without this it would keep showing
    // whatever the previous thread last rendered until a new event happened to arrive.
    catchUpActiveMessages(); // background: append anything that arrived while it was away
    return;
  }

  // First open of this thread: build the feed from scratch.
  const cache = (feedCache[id] = newFeedCache());
  bindThreadState(cache);
  feed.innerHTML = "";
  try {
    const r = await (
      await fetch(`/api/messages?token=${encodeURIComponent(session.token)}&thread=${encodeURIComponent(id)}`)
    ).json();
    if (myOpen !== openSeq) return; // switched threads while loading — abandon this load
    // Build the history off-DOM, then attach it in one shot. Appending live (one
    // node per awaited decrypt) reflowed #feed on every message and left it pinned
    // to the top until the whole load finished, then snapped to the bottom — a
    // cascade of visible layout shift on first open. A detached fragment never
    // paints mid-build, so the feed appears complete, already at the latest message.
    const frag = document.createDocumentFragment();
    resetThread(id); // fold this thread's app state fresh from the loaded window
    await seedAppState(id); // snapshot + catch-up first, so state predates the window
    if (myOpen !== openSeq) return; // switched threads while seeding — abandon
    for (const m of r.messages || []) await appendMessage(id, m, false, frag, cache);
    if (myOpen !== openSeq) return; // switched away mid-build — don't attach a stale feed
    feed.appendChild(frag);
    cache.loaded = true;
    if (id === activeId) renderActiveSurfaces(); // paint app panels from the folded state
  } catch (e) {
    console.error("load messages", e);
  }
  if (myOpen === openSeq) pinFeedToBottom(feed, myOpen);
  if (!isCoarse) document.getElementById("text").focus();
}

// Pin the feed to the bottom, and keep it pinned for a short settle window as
// images / link previews finish loading and grow the feed (otherwise opening a
// chat lands a message or two short of the latest). Yields immediately if the
// user scrolls up, or if they switch threads.
function pinFeedToBottom(feed, gen) {
  if (!feed) return;
  feedAtBottom = true; // a deliberate pin IS "at the bottom", even if no scroll event fires
  feed.scrollTop = feed.scrollHeight;
  let active = true;
  const onScroll = () => {
    // A scroll event with the viewport well off the bottom means the user scrolled
    // up (content growth changes scrollHeight, which doesn't fire 'scroll').
    if (feed.scrollHeight - feed.scrollTop - feed.clientHeight > 60) active = false;
  };
  feed.addEventListener("scroll", onScroll, { passive: true });
  const stopAt = Date.now() + 1500;
  const tick = () => {
    if (!active || gen !== openSeq || !document.body.contains(feed)) {
      feed.removeEventListener("scroll", onScroll);
      return;
    }
    feed.scrollTop = feed.scrollHeight;
    if (Date.now() < stopAt) requestAnimationFrame(tick);
    else feed.removeEventListener("scroll", onScroll);
  };
  requestAnimationFrame(tick);
}

const PREBUILD_MAX = 10; // cap on chats warmed on load (a safety net over "visible")

// Build a thread's feed off-screen into its feedCache entry, so the *first* tap
// into it is the instant-restore path in openThread — no fetch round-trip, no
// flash. Idempotent, and isolated from the open thread: it writes only into this
// thread's own cache entry (the explicit `cache` arg threaded through
// appendMessage), never the active-thread globals, so it's safe to run in the
// background while another chat is open.
async function prebuildThread(id) {
  if (id === activeId || feedCache[id] || !threadKeys[id]) return;
  const cache = (feedCache[id] = newFeedCache()); // claim the slot so nothing double-builds
  await seedAppState(id); // app state from snapshot + catch-up (fold-only, no DOM)
  try {
    const r = await (
      await fetch(`/api/messages?token=${encodeURIComponent(session.token)}&thread=${encodeURIComponent(id)}`)
    ).json();
    if (feedCache[id] !== cache) return; // opened for real meanwhile — let that build win
    const frag = document.createDocumentFragment();
    for (const m of r.messages || []) await appendMessage(id, m, false, frag, cache);
    if (feedCache[id] !== cache) return; // superseded while decrypting
    cache.nodes = frag; // parked; openThread re-attaches it instantly
    cache.scrollTop = null; // null → pin to bottom on first show
    cache.loaded = true;
  } catch {
    if (feedCache[id] === cache) delete feedCache[id]; // failed — let a real open retry cleanly
  }
}

// After first paint, warm the chats visible in the list so tapping any of them is
// instant. Only above-the-fold rows (the flash the user sees is the initial fetch),
// one at a time at idle so it never competes with the open thread or first paint.
function prebuildVisibleThreads() {
  const run = async () => {
    for (const id of visibleThreadIds()) await prebuildThread(id);
  };
  if (typeof requestIdleCallback === "function") requestIdleCallback(() => run());
  else setTimeout(run, 200);
}

// Thread ids whose list rows are on-screen (capped). Falls back to the top rows
// when the list isn't laid out — e.g. mobile currently showing a thread.
function visibleThreadIds() {
  const list = document.getElementById("thread-list");
  if (!list) return [];
  const rows = [...list.querySelectorAll(".thread-row")];
  const vh = window.innerHeight || document.documentElement.clientHeight || 0;
  const onScreen = [];
  for (const row of rows) {
    const b = row.getBoundingClientRect();
    if (b.width === 0 && b.height === 0) continue; // not laid out (hidden pane)
    if (b.bottom > 0 && b.top < vh) onScreen.push(row.dataset.id);
  }
  const ids = onScreen.length ? onScreen : rows.map((r) => r.dataset.id);
  return ids.filter(Boolean).slice(0, PREBUILD_MAX);
}

// `container` lets the first open build the whole history into a detached fragment
// (see openThread) so there's no per-message reflow; live appends omit it and
// target the real #feed. Scroll/query still resolve against #feed either way.
async function appendMessage(threadId, m, scroll = true, container = null, cache = null) {
  // A live append (no container) must target the open thread. Off-DOM builds — the
  // first-open fragment and prebuildThread — pass a container and write into an
  // explicit cache entry, so they're allowed to run for any thread.
  if (!container && threadId !== activeId) return;
  const key = threadKeys[threadId];
  if (!key) return;
  let data;
  try {
    data = await decrypt(key, m.blob);
  } catch {
    return; // can't decrypt — skip
  }
  if (!container && threadId !== activeId) return; // switched mid-decrypt — don't bleed into the new feed
  // A mini-app event, not a chat message: fold it into the app's state and give
  // the owning app an optional line in the stream — never a chat bubble. Runs for
  // both history (folds the loaded window) and live appends.
  if (isAppType(data.type)) {
    const app = foldEvent(threadId, data, { id: m.id, ts: data.ts });
    const line = renderAppLine(app, data, { id: m.id, ts: data.ts });
    if (line) {
      const dest = container || document.getElementById("feed");
      if (dest) dest.appendChild(line);
      if (!container && scroll) {
        const f = document.getElementById("feed");
        if (f) f.scrollTop = f.scrollHeight;
      }
    }
    if (threadId === activeId) renderActiveSurfaces();
    return;
  }
  // The state maps this message registers into: an explicit entry for off-DOM
  // builds, else the active thread's — whose maps ARE the globals (bindThreadState),
  // so live/catch-up appends behave exactly as before.
  const st = cache || feedCache[threadId];
  if (!st) return;
  // Their message just arrived → they're no longer typing. Clear it immediately
  // rather than waiting out the typing-beat expiry (the guaranteed signal). A
  // background prebuild (cache set) must never touch the open thread's typing.
  if (!cache && data.name && typingUntil.delete(data.name)) renderTyping();
  const feed = document.getElementById("feed");
  const target = container || feed; // where the node lands; feed for live appends
  const mine = ownMessage(data, myUserId, session.name);
  const t = threads.find((x) => x.id === threadId);
  const wrap = document.createElement("div");
  wrap.className = "msg " + (mine ? "me" : "them");
  wrap.dataset.id = m.id; // lets a reply quote scroll back to this message
  wrap.dataset.t = data.ts || m.created_at * 1000; // drives the time separators
  wrap.dataset.sender = data.name || ""; // drives sender-name collapse
  if (data.replyTo && data.replyTo.id) wrap.dataset.replyTo = data.replyTo.id;
  if (!mine && t && t.kind === "group") {
    const nm = document.createElement("div");
    nm.className = "name";
    nm.style.display = "flex"; // center the name text with its AI/BOT badge
    nm.style.alignItems = "center";
    nm.textContent = data.name || "";
    // Badge bot senders on the name label itself, so "who's a bot" is visible
    // on every message, not just in the picker. Sender names aren't signed, so
    // this is matched against the roster's agent labels (same trust level as
    // the name shown beside it).
    const ag = roster.find((e) => e.is_agent && e.label === data.name);
    if (ag) nm.appendChild(agentTag(true, ag.kind));
    wrap.appendChild(nm);
  }
  // The bubble + its quote/image/preview + hover icons + exact time live in
  // .content, which is the positioning context for the hover affordances.
  // Reactions sit OUTSIDE it (below), so the reply/edit icons and the hover time
  // center on the bubble, not on the bubble-plus-reactions.
  const content = document.createElement("div");
  content.className = "content";
  // A reply shows a tappable quote of its parent above everything else.
  if (data.replyTo) content.appendChild(buildReplyQuote(data.replyTo));
  // Attachments render above the text bubble: images inline, other files as a
  // download chip. A text-less attachment has no bubble.
  for (const a of data.attachments || []) {
    if (a.type && a.type.startsWith("image/")) {
      const img = document.createElement("img");
      img.className = "msg-image";
      img.alt = a.name || "photo";
      // Reserve the image's final box *before* the blob decrypts. aspect-ratio
      // alone can't do it: an unloaded <img> has no intrinsic width, so with only
      // a max-width it lays out 0×0 and the bubble collapses until the photo pops
      // in — the "bubbles run into each other then jump" shift on first open. Give
      // it a definite width (the same 260×320 cap as .msg-image, scaled to the
      // real dimensions, never upscaled) so the height is reserved up front.
      if (a.w && a.h) {
        img.style.aspectRatio = `${a.w} / ${a.h}`;
        const scale = Math.min(260 / a.w, 320 / a.h, 1);
        img.style.width = Math.round(a.w * scale) + "px";
      }
      loadBlob(a.id, threadId).then((url) => {
        if (url) {
          img.src = url;
          img.onclick = () => openLightbox(url, img);
          if (scroll) feed.scrollTop = feed.scrollHeight;
        }
      });
      content.appendChild(img);
    } else {
      content.appendChild(buildFileCard(a, threadId));
    }
  }
  if (data.text) {
    const bubble = document.createElement("div");
    // A message that's nothing but a few emoji renders large and bubble-less
    // (à la Messages). Anything alongside it — an attachment — makes it a
    // normal captioned message, so it keeps its bubble.
    const hasAttachments = Array.isArray(data.attachments) && data.attachments.length > 0;
    const jumbo = !hasAttachments && emojiOnlyCount(data.text) > 0;
    bubble.className = jumbo ? "bubble jumbo-emoji" : "bubble";
    renderText(bubble, data.text);
    content.appendChild(bubble);
    const link = firstLink(data.text);
    // A YouTube link gets a click-to-play video card instead of the OG unfurl —
    // built purely from the URL, so the server never sees it (unlike unfurl).
    const yt = link && youtubeId(link);
    if (yt) content.appendChild(buildYouTubeCard(yt));
    else if (link) addLinkPreview(content, link);
  }
  // Helper-proposed one-tap actions render as chips under the bubble (both the
  // history and live paths come through here). sanitizeActions whitelists.
  const chips = sanitizeActions(data.actions);
  if (chips.length) content.appendChild(buildActionChips(chips));
  // Reply/edit affordances: desktop hover icons (reply on any message; edit on
  // your own in-window ones), touch swipe-right to reply. The press-hold /
  // double-tap picker also offers both, via the replyMeta stored in msgData.
  const replyMeta = { id: m.id, name: data.name, snippet: replySnippet(data) };
  if (isCoarse) {
    attachSwipeReply(wrap, replyMeta);
  } else {
    // Desktop: a full-height strip beside the bubble with the action icons and the
    // exact time, all revealed on hover (see .msg-actions). Full height so the
    // pointer can travel from anywhere in the bubble straight to an icon.
    const actions = document.createElement("div");
    actions.className = "msg-actions";
    actions.appendChild(buildHoverReact(m.id));
    actions.appendChild(buildHoverReply(replyMeta));
    const remaining = m.created_at * 1000 + EDIT_WINDOW_MS - Date.now();
    if (mine && data.text && remaining > 0) {
      const editBtn = buildHoverEdit(m.id);
      actions.appendChild(editBtn);
      setTimeout(() => editBtn.remove(), remaining); // drop it when the window lapses
    }
    const timeEl = document.createElement("span");
    timeEl.className = "msg-time";
    timeEl.textContent = formatTime(data.ts || m.created_at * 1000);
    actions.appendChild(timeEl);
    content.appendChild(actions);
  }
  wrap.appendChild(content);
  // Reactions: track which are mine (server's per-message flag), render the chips
  // below the bubble (outside .content), and wire the press-hold / double-tap picker.
  for (const r of m.reactions || []) {
    if (r.mine) st.myReactions.add(`${m.id}|${r.emoji}`);
  }
  renderReactions(wrap, m.id, m.reactions || [], st.myReactions);
  attachReactionGesture(wrap, m.id);
  // Count this reply against its parent, so the parent's tag can show "N Replies".
  if (data.replyTo && data.replyTo.id) bumpReplyCount(data.replyTo.id, st);
  // A persistent "N Replies" tag below the message, tappable to jump to the first
  // reply. Hidden until a reply arrives.
  const replyCount = document.createElement("div");
  replyCount.className = "reply-count";
  replyCount.hidden = true;
  replyCount.onclick = () => {
    const first = feed.querySelector(`.msg[data-reply-to="${m.id}"]`);
    if (first) scrollToMessage(first.dataset.id);
  };
  wrap.appendChild(replyCount);
  st.replyCountEls[m.id] = replyCount;
  paintReplyCount(m.id, st); // reflect replies that may already have arrived
  if (m.edited_at) markEdited(wrap); // persistent "Edited" label below the bubble
  st.msgEls[m.id] = wrap;
  st.msgData[m.id] = { mine, createdAt: m.created_at, data, replyMeta };
  if (scroll) wrap.classList.add("appear"); // live send/receive eases in; history doesn't
  // A live append lands above the in-feed typing row (someone else may still be
  // typing) so the indicator stays glued below the newest message.
  if (target === feed && typingEl && typingEl.parentNode === feed) feed.insertBefore(wrap, typingEl);
  else target.appendChild(wrap);
  refreshSeparator(wrap); // centered time separator above, if the gap warrants
  refreshSenderName(wrap); // hide a repeated "them" name within a run
  if (scroll) {
    // A live send/receive glides the feed up so the new bubble eases into view.
    // Reduced-motion falls back to an instant jump.
    if (matchMedia("(prefers-reduced-motion: reduce)").matches) {
      feed.scrollTop = feed.scrollHeight;
    } else {
      feed.scrollTo({ top: feed.scrollHeight, behavior: "smooth" });
    }
  }
}

// A click-to-play YouTube card: thumbnail + play button, swapped for the real
// player only on tap — so nothing loads from YouTube (beyond the thumbnail
// image) unless someone chooses to play. The embed uses youtube-nocookie.com
// (YouTube's reduced-tracking domain) with rel=0 (related videos limited to the
// same channel). yt is youtubeId()'s validated { id, start } — an 11-char id
// and integer seconds — so the URL is safe by construction.
function buildYouTubeCard(yt) {
  const card = document.createElement("div");
  card.className = "yt-card";
  const btn = document.createElement("button");
  btn.type = "button";
  btn.className = "yt-poster";
  btn.setAttribute("aria-label", "Play video");
  const img = document.createElement("img");
  img.className = "yt-thumb";
  img.alt = "";
  img.loading = "lazy";
  img.src = `https://i.ytimg.com/vi/${yt.id}/hqdefault.jpg`;
  // A dead/private video serves a grey 120px placeholder; drop to a plain card.
  img.onload = () => {
    if (img.naturalWidth <= 120) card.classList.add("yt-bare");
  };
  img.onerror = () => card.classList.add("yt-bare");
  const play = document.createElement("span");
  play.className = "yt-play";
  play.innerHTML = ICON_PLAY; // static in-code SVG (safe)
  btn.appendChild(img);
  btn.appendChild(play);
  btn.onclick = () => {
    const frame = document.createElement("iframe");
    frame.className = "yt-frame";
    frame.src =
      `https://www.youtube-nocookie.com/embed/${yt.id}?autoplay=1&rel=0` +
      (yt.start ? `&start=${yt.start}` : "");
    frame.allow = "autoplay; encrypted-media; fullscreen; picture-in-picture";
    frame.allowFullscreen = true;
    frame.title = "YouTube video";
    btn.replaceWith(frame);
  };
  card.appendChild(btn);
  return card;
}

// Fetch an OpenGraph preview for a URL and append a card below the bubble. The
// server briefly sees the URL to build the card (the one documented exception);
// the card image loads from its origin (no proxy).
async function addLinkPreview(wrap, url) {
  let pv;
  try {
    pv = await (
      await fetch(`/api/unfurl?token=${encodeURIComponent(session.token)}&url=${encodeURIComponent(url)}`)
    ).json();
  } catch {
    return;
  }
  if (!pv || !pv.ok || (!pv.title && !pv.image)) return;
  const card = document.createElement("a");
  card.className = "link-preview";
  card.href = url;
  card.target = "_blank";
  card.rel = "noopener noreferrer";
  if (pv.image) {
    const img = document.createElement("img");
    img.className = "lp-image";
    img.alt = "";
    img.src = pv.image;
    img.onerror = () => img.remove();
    card.appendChild(img);
  }
  const body = document.createElement("div");
  body.className = "lp-body";
  if (pv.title) {
    const t = document.createElement("div");
    t.className = "lp-title";
    t.textContent = pv.title;
    body.appendChild(t);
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
    host.textContent = new URL(url).host;
  } catch {}
  body.appendChild(host);
  card.appendChild(body);
  const reactions = wrap.querySelector(".reactions");
  if (reactions) wrap.insertBefore(card, reactions);
  else wrap.appendChild(card);
}

// Append a persistent "Edited" label below a message (once).
function markEdited(wrap) {
  if (wrap.querySelector(".edited-tag")) return;
  const e = document.createElement("div");
  e.className = "edited-tag";
  e.textContent = "Edited";
  wrap.appendChild(e);
}

// Bump (and repaint) the reply tally for a parent message as replies to it arrive.
// `st` targets a specific thread's cache entry (prebuild / first-open); omitted, it
// falls back to the active thread's globals.
function bumpReplyCount(parentId, st) {
  const counts = st ? st.replyCounts : replyCounts;
  counts[parentId] = (counts[parentId] || 0) + 1;
  paintReplyCount(parentId, st);
}

function paintReplyCount(parentId, st) {
  const el = (st ? st.replyCountEls : replyCountEls)[parentId];
  if (!el) return; // parent older than the loaded window — nothing to mark
  const n = (st ? st.replyCounts : replyCounts)[parentId] || 0;
  el.textContent = n === 1 ? "1 Reply" : n + " Replies";
  el.hidden = n === 0;
}

// Render a message's reaction chips (rebuilds the row in place). "Mine" chips are
// highlighted; tapping a chip toggles that reaction. `mineSet` targets a specific
// thread's reaction set (prebuild / first-open); omitted, it uses the active one.
function renderReactions(wrap, msgId, reactions, mineSet) {
  const mine = mineSet || myReactions;
  const old = wrap.querySelector(".reactions");
  if (old) old.remove();
  if (!reactions || !reactions.length) return;
  const row = document.createElement("div");
  row.className = "reactions";
  for (const r of reactions) {
    if (!r.count) continue;
    const chip = document.createElement("button");
    chip.className = "reaction-chip" + (mine.has(`${msgId}|${r.emoji}`) ? " mine" : "");
    chip.textContent = `${r.emoji} ${r.count}`;
    chip.onclick = (e) => {
      e.stopPropagation();
      toggleReaction(msgId, r.emoji);
    };
    row.appendChild(chip);
  }
  // Keep chips above the reply/edited tags even when re-rendered on a live update.
  const anchor = wrap.querySelector(".reply-count");
  if (anchor) wrap.insertBefore(row, anchor);
  else wrap.appendChild(row);
}

function toggleReaction(msgId, emoji) {
  if (!ws || ws.readyState !== WebSocket.OPEN) return;
  const key = `${msgId}|${emoji}`;
  const mine = myReactions.has(key);
  if (mine) myReactions.delete(key);
  else myReactions.add(key);
  ws.send(JSON.stringify({ type: mine ? "unreact" : "react", thread_id: activeId, message_id: Number(msgId), emoji }));
}

// Open the emoji picker over a message; press-and-hold (desktop) or double-tap
// (touch) trigger it. Tapping an emoji toggles that reaction.
function openReactionPicker(msgId, anchor) {
  document.querySelector(".emoji-picker")?.remove();
  const pop = document.createElement("div");
  pop.className = "emoji-picker";
  for (const emoji of REACTIONS) {
    const b = document.createElement("button");
    b.className = "emoji-opt";
    b.textContent = emoji;
    b.onclick = () => {
      toggleReaction(msgId, emoji);
      pop.remove();
    };
    pop.appendChild(b);
  }
  const d = msgData[msgId];
  // Reply to any message (icon, set off from the emoji row).
  if (d && d.replyMeta) {
    const reply = document.createElement("button");
    reply.className = "picker-action";
    reply.innerHTML = ICON_REPLY; // static in-code SVG (safe)
    reply.setAttribute("aria-label", "Reply");
    reply.title = "Reply";
    reply.onclick = () => {
      startReply(d.replyMeta);
      pop.remove();
    };
    pop.appendChild(reply);
  }
  // Edit, for your own messages still within the edit window (server enforces it).
  if (d && d.mine && d.data && d.data.text && Date.now() - d.createdAt * 1000 < EDIT_WINDOW_MS) {
    const edit = document.createElement("button");
    edit.className = "picker-action";
    edit.innerHTML = ICON_EDIT; // static in-code SVG (safe)
    edit.setAttribute("aria-label", "Edit");
    edit.title = "Edit";
    edit.onclick = () => {
      startEdit(msgId);
      pop.remove();
    };
    pop.appendChild(edit);
  }
  // Delete (unsend), for your own messages — any time.
  if (d && d.mine) {
    const del = document.createElement("button");
    del.className = "picker-action";
    del.innerHTML = ICON_TRASH; // static in-code SVG (safe)
    del.setAttribute("aria-label", "Delete");
    del.title = "Delete";
    del.onclick = () => {
      pop.remove();
      if (confirm("Delete this message for everyone? This can't be undone.")) deleteMessage(msgId);
    };
    pop.appendChild(del);
  }
  // Actions mini-apps contribute (e.g. "Save link"). Each carries an emoji glyph
  // rendered as textContent — no innerHTML for anything an app supplies.
  for (const act of appMessageActions(msgId)) {
    const b = document.createElement("button");
    b.className = "picker-action";
    b.textContent = act.glyph;
    b.setAttribute("aria-label", act.label);
    b.title = act.label;
    b.onclick = () => {
      act.run();
      pop.remove();
    };
    pop.appendChild(b);
  }
  document.body.appendChild(pop);
  const r = anchor.getBoundingClientRect();
  pop.style.top = `${Math.max(8, r.top - pop.offsetHeight - 8)}px`;
  pop.style.left = `${Math.min(r.left, window.innerWidth - pop.offsetWidth - 8)}px`;
  const close = (e) => {
    if (!pop.contains(e.target)) {
      pop.remove();
      document.removeEventListener("pointerdown", close, true);
    }
  };
  setTimeout(() => document.addEventListener("pointerdown", close, true), 0);
}

// Actions mini-apps contribute for this message (e.g. Bookmarks' "Save link" on
// any message with a link). Each: { label, glyph, run } — an emoji glyph instead
// of an SVG icon, so the app stays self-contained. Empty unless an app opts in.
function appMessageActions(msgId) {
  const d = msgData[msgId];
  if (!d || !d.data) return [];
  return messageActionsFor({ text: d.data.text || "", from: d.data.name || "" });
}

// The actions in the mobile long-press menu, in a sensible order: Reply, Copy, then
// app actions (Save link…), then your-own Edit (in-window) and Delete. Each is
// { label, icon | glyph, danger?, run }.
function messageActions(msgId) {
  const d = msgData[msgId];
  if (!d) return [];
  const acts = [];
  if (d.replyMeta) acts.push({ label: "Reply", icon: ICON_REPLY, run: () => startReply(d.replyMeta) });
  if (d.data && d.data.text) acts.push({ label: "Copy", icon: ICON_COPY, run: () => copyMessageText(d.data.text) });
  for (const a of appMessageActions(msgId)) acts.push({ label: a.label, glyph: a.glyph, run: a.run });
  if (d.mine && d.data && d.data.text && Date.now() - d.createdAt * 1000 < EDIT_WINDOW_MS)
    acts.push({ label: "Edit", icon: ICON_EDIT, run: () => startEdit(msgId) });
  if (d.mine)
    acts.push({
      label: "Delete",
      icon: ICON_TRASH,
      danger: true,
      run: () => {
        if (confirm("Delete this message for everyone? This can't be undone.")) deleteMessage(msgId);
      },
    });
  return acts;
}

async function copyMessageText(text) {
  try {
    await navigator.clipboard.writeText(text);
    toast("Copied");
  } catch {
    toast("Couldn't copy");
  }
}

// A brief status pill (reuses the #toast element).
let toastTimer;
function toast(msg) {
  const t = document.getElementById("toast");
  if (!t) return;
  t.textContent = msg;
  t.classList.add("show");
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => t.classList.remove("show"), 1600);
}

// Mobile long-press menu (WhatsApp-style): a dim backdrop with the emoji reactions
// floating above the message and a labelled action menu below it.
function openMessageSheet(msgId, wrap) {
  document.querySelector(".msg-sheet")?.remove();
  const bubble = wrap.querySelector(".bubble") || wrap;
  const brect = bubble.getBoundingClientRect(); // for horizontal alignment
  const rect = wrap.getBoundingClientRect(); // the whole message (what we lift)
  const mine = !!(msgData[msgId] && msgData[msgId].mine);

  const backdrop = document.createElement("div");
  backdrop.className = "msg-sheet";

  // A non-interactive copy of the message, lifted above the dim so it stays legible
  // while the reactions float above it and the menu below — the whole cluster is
  // repositioned vertically so both fit even when the message is at the screen edge.
  const clone = wrap.cloneNode(true);
  clone.classList.add("msg-sheet-clone");
  clone.classList.remove("appear");
  clone.style.left = rect.left + "px";
  clone.style.width = rect.width + "px";

  const reactions = document.createElement("div");
  reactions.className = "msg-sheet-reactions";
  for (const emoji of REACTIONS) {
    const b = document.createElement("button");
    b.className = "sheet-emoji";
    b.textContent = emoji;
    b.onclick = () => {
      toggleReaction(msgId, emoji);
      close();
    };
    reactions.appendChild(b);
  }

  const menu = document.createElement("div");
  menu.className = "msg-sheet-menu";
  for (const a of messageActions(msgId)) {
    const item = document.createElement("button");
    item.className = "msg-sheet-item" + (a.danger ? " danger" : "");
    const label = document.createElement("span");
    label.textContent = a.label;
    const icon = document.createElement("span");
    icon.className = "msg-sheet-icon";
    if (a.glyph) icon.textContent = a.glyph; // app action: emoji glyph (textContent)
    else icon.innerHTML = a.icon; // static in-code SVG (safe)
    item.appendChild(label);
    item.appendChild(icon);
    item.onclick = () => {
      a.run();
      close();
    };
    menu.appendChild(item);
  }

  backdrop.appendChild(clone);
  backdrop.appendChild(reactions);
  backdrop.appendChild(menu);
  document.body.appendChild(backdrop);

  const M = 8;
  const GAP = 10;
  const vw = window.innerWidth;
  const vh = window.innerHeight;
  const rH = reactions.offsetHeight;
  const mH = menu.offsetHeight;
  // Cap the lifted message so the reactions + menu always fit around it.
  const maxMsgH = Math.max(60, vh - 2 * M - rH - mH - 2 * GAP);
  const bH = Math.min(rect.height, maxMsgH);
  if (rect.height > bH) {
    clone.style.maxHeight = bH + "px";
    clone.style.overflow = "hidden";
  }
  // Keep the message near where it was, but slide it just enough that the reactions
  // fit above and the menu below.
  const minTop = M + rH + GAP;
  const maxTop = Math.max(minTop, vh - M - mH - GAP - bH);
  const msgTop = Math.max(minTop, Math.min(rect.top, maxTop));
  clone.style.top = msgTop + "px";

  const placeX = (el) => {
    const w = el.offsetWidth;
    const left = mine ? brect.right - w : brect.left;
    return Math.max(M, Math.min(left, vw - w - M));
  };
  reactions.style.top = msgTop - GAP - rH + "px";
  reactions.style.left = placeX(reactions) + "px";
  menu.style.top = msgTop + bH + GAP + "px";
  menu.style.left = placeX(menu) + "px";

  // Hide the original while its lifted copy is shown; restore on close.
  wrap.style.visibility = "hidden";

  function close() {
    wrap.style.visibility = "";
    backdrop.remove();
    document.removeEventListener("pointerdown", onDoc, true);
    document.removeEventListener("keydown", onEsc);
  }
  const onDoc = (e) => {
    if (!reactions.contains(e.target) && !menu.contains(e.target)) close();
  };
  const onEsc = (e) => {
    if (e.key === "Escape") {
      e.preventDefault();
      close();
    }
  };
  // Deferred so the press that opened the sheet doesn't immediately close it.
  setTimeout(() => {
    document.addEventListener("pointerdown", onDoc, true);
    document.addEventListener("keydown", onEsc);
  }, 0);
}

// Double-tap (touch) → a quick emoji reactions bar. Just the emojis: the actions
// (reply/copy/edit/delete) live in the long-press menu. Reuses the compact picker.
function openReactionBar(msgId, anchor) {
  document.querySelector(".emoji-picker")?.remove();
  const pop = document.createElement("div");
  pop.className = "emoji-picker";
  for (const emoji of REACTIONS) {
    const b = document.createElement("button");
    b.className = "emoji-opt";
    b.textContent = emoji;
    b.onclick = () => {
      toggleReaction(msgId, emoji);
      pop.remove();
    };
    pop.appendChild(b);
  }
  document.body.appendChild(pop);
  const r = anchor.getBoundingClientRect();
  pop.style.top = `${Math.max(8, r.top - pop.offsetHeight - 8)}px`;
  pop.style.left = `${Math.min(r.left, window.innerWidth - pop.offsetWidth - 8)}px`;
  const close = (e) => {
    if (!pop.contains(e.target)) {
      pop.remove();
      document.removeEventListener("pointerdown", close, true);
    }
  };
  setTimeout(() => document.addEventListener("pointerdown", close, true), 0);
}

// Touch: long-press → the message menu (reactions + reply/copy/edit/delete); a quick
// double-tap → the reactions bar. Desktop keeps press-and-hold (≈450ms) opening the
// emoji/action picker + the hover strip.
function attachReactionGesture(wrap, msgId) {
  if (isCoarse) {
    let timer = null;
    let sx = 0;
    let sy = 0;
    let lastTap = 0;
    let longFired = false;
    const cancel = () => {
      if (timer) {
        clearTimeout(timer);
        timer = null;
      }
    };
    wrap.addEventListener(
      "touchstart",
      (e) => {
        cancel();
        longFired = false;
        if (e.touches.length !== 1) return;
        sx = e.touches[0].clientX;
        sy = e.touches[0].clientY;
        timer = setTimeout(() => {
          timer = null;
          longFired = true;
          openMessageSheet(msgId, wrap);
        }, 500);
      },
      { passive: true }
    );
    wrap.addEventListener(
      "touchmove",
      (e) => {
        if (!timer) return;
        const t = e.touches[0];
        // A drag (swipe-to-reply or a scroll) isn't a long-press.
        if (Math.abs(t.clientX - sx) > 10 || Math.abs(t.clientY - sy) > 10) cancel();
      },
      { passive: true }
    );
    wrap.addEventListener("touchend", () => {
      const wasLong = longFired;
      cancel();
      if (wasLong) {
        lastTap = 0; // the long-press already opened the menu — not a tap
        return;
      }
      const now = Date.now();
      if (now - lastTap < 300) {
        lastTap = 0;
        openReactionBar(msgId, wrap); // second quick tap
      } else {
        lastTap = now;
      }
    });
    wrap.addEventListener("touchcancel", () => {
      cancel();
      lastTap = 0;
    });
  } else {
    let timer = null;
    const cancel = () => {
      clearTimeout(timer);
      timer = null;
    };
    wrap.addEventListener("mousedown", () => {
      timer = setTimeout(() => openReactionPicker(msgId, wrap), 450);
    });
    wrap.addEventListener("mouseup", cancel);
    wrap.addEventListener("mouseleave", cancel);
    wrap.addEventListener("mousemove", cancel);
  }
}

// ---- replies ------------------------------------------------------------
// The reply link rides inside the encrypted payload (payload.replyTo =
// {id, name, snippet}); the server never learns who replied to whom.

// Scroll to the replied-to message and flash it, if it's still loaded.
function scrollToMessage(id) {
  const target = document.querySelector(`.msg[data-id="${id}"]`);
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

// Desktop-only: a reply icon revealed beside the bubble on hover, so reply is
// discoverable without the press-and-hold. (Touch uses swipe-right instead.)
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

// Desktop-only edit icon, mirroring buildHoverReply — only for your own in-window
// messages, so editing is discoverable without the press-and-hold picker.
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

// Desktop-only react icon beside the reply icon; opens the emoji picker anchored
// to itself.
function buildHoverReact(id) {
  const b = document.createElement("button");
  b.type = "button";
  b.className = "react-hover";
  b.innerHTML = ICON_REACT;
  b.setAttribute("aria-label", "React");
  b.onclick = (e) => {
    e.stopPropagation();
    openReactionPicker(id, b);
  };
  return b;
}

// Swipe a message to the right (touch) to reply — à la Messages/WhatsApp. The
// message follows the finger; release past the threshold opens the reply.
// touch-action: pan-y (CSS) keeps vertical scrolling native while we take the
// horizontal drag; a small reply arrow fades in as you drag.
function attachSwipeReply(el, meta) {
  const TRIGGER = 56;
  const MAX = 80;
  let startX = 0,
    startY = 0,
    dx = 0,
    mode = "", // "" undecided, "swipe", or "no" (vertical/other)
    icon = null,
    raf = 0;

  // Write the transform once per frame (rAF-batched) using translate3d, which
  // keeps the bubble on a GPU compositor layer — no per-move repaint of the
  // subtree, so the drag stays smooth even in the iOS webview.
  const render = () => {
    raf = 0;
    el.style.transform = "translate3d(" + dx + "px,0,0)";
    if (icon) icon.style.opacity = Math.min(1, dx / TRIGGER);
  };
  const schedule = () => {
    if (!raf) raf = requestAnimationFrame(render);
  };

  const cleanup = (animate) => {
    if (raf) {
      cancelAnimationFrame(raf);
      raf = 0;
    }
    if (icon) {
      icon.remove();
      icon = null;
    }
    if (animate) {
      el.style.transition = "transform 0.18s ease";
      el.style.transform = "translate3d(0,0,0)";
      const done = () => {
        el.style.transition = "";
        el.style.transform = "";
        el.style.willChange = "";
        el.removeEventListener("transitionend", done);
      };
      el.addEventListener("transitionend", done);
    } else {
      el.style.transition = "";
      el.style.transform = "";
      el.style.willChange = "";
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
        el.style.willChange = "transform"; // promote the bubble to its own layer for the drag
        icon = document.createElement("div");
        icon.className = "swipe-reply-icon";
        icon.innerHTML = ICON_REPLY;
        el.appendChild(icon);
      }
    }
    if (mode !== "swipe") return;
    dx = Math.max(0, Math.min(ax, MAX));
    schedule();
  });
  const onEnd = (e) => {
    if (e.pointerType && e.pointerType !== "touch") return;
    if (mode === "swipe") {
      const trigger = dx >= TRIGGER;
      cleanup(true);
      if (trigger) startReply(meta);
    }
    mode = "";
  };
  el.addEventListener("pointerup", onEnd);
  el.addEventListener("pointercancel", onEnd);
}

// Begin replying: stage the parent and show a cancelable banner above the
// composer. Replying and editing are mutually exclusive.
function startReply(meta) {
  if (!meta) return;
  cancelEdit();
  replyingTo = meta;
  const feed = document.getElementById("feed");
  const atBottom = feed && feed.scrollHeight - feed.scrollTop - feed.clientHeight < 80;
  const box = document.getElementById("composer-reply");
  box.innerHTML = "";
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
  box.appendChild(bar);
  box.classList.remove("hidden");
  if (atBottom && feed) feed.scrollTop = feed.scrollHeight;
  // The native shell draws its own reply banner (this one is display:none in
  // embed mode) and focuses its own composer.
  if (embed) nativePost({ replying: { name: meta.name || "", snippet: meta.snippet || "" } });
  else document.getElementById("text").focus();
  // ESC key cancels reply but preserves text
  const replyEscHandler = (e) => {
    if (e.key === "Escape" && replyingTo) {
      e.preventDefault();
      cancelReply();
    }
  };
  document.addEventListener("keydown", replyEscHandler);
  // Store handler so it can be removed if a new reply starts or edit begins
  replyEscHandler._bound = true;
  cancelReply._escHandler = replyEscHandler;
}

function cancelReply() {
  if (cancelReply._escHandler) {
    document.removeEventListener("keydown", cancelReply._escHandler);
    cancelReply._escHandler = null;
  }
  replyingTo = null;
  const box = document.getElementById("composer-reply");
  if (box) {
    box.innerHTML = "";
    box.classList.add("hidden");
  }
  if (embed) nativePost({ replying: null });
}

// Returns true when the composer should be reset (message sent, or nothing to
// send), and false when it should be left intact — i.e. an attachment is still
// uploading, so the caller keeps the typed text rather than wiping it.
// Render a command's private "only visible to you" reply into the original feed
// (a client-only row — never sent, gone on reload). The chat mini-app has its
// own copy against .chatapp-feed.
function showLocalNotice(response) {
  const feed = document.getElementById("feed");
  if (!feed) return;
  feed.appendChild(buildLocalNotice(response));
  feed.scrollTop = feed.scrollHeight;
}

function sendMessage(raw) {
  const text = emojify((raw || "").trim()); // :tada: → 🎉 before encrypting
  // Can't send right now (no open thread, or the socket is down / reconnecting) —
  // return false so the composer keeps what's typed rather than clearing it. The
  // send button is greyed meanwhile, but Enter can still land here.
  if (!activeId || !ws || ws.readyState !== WebSocket.OPEN) return false;

  // A slash command (e.g. "/todo buy milk", or an unknown "/foo"): handle it
  // instead of sending a chat message, answering in place with a private "only
  // visible to you" reply appended to this feed. Skipped while editing so you can
  // still edit a message whose text starts with "/".
  if (editing == null && runCommand(text, activeId, showLocalNotice)) return true;

  // Editing an existing message: re-encrypt the original payload with new text
  // (preserving its name + any attachments) and send an edit.
  if (editing != null) {
    // Capture the id before cancelEdit() (below) resets `editing` to null — the
    // encrypt().then() send is async, so reading `editing` inside it would race
    // and ship message_id: null, which the server drops.
    const id = editing;
    const orig = msgData[id] && msgData[id].data;
    if (text && orig) {
      encrypt(threadKeys[activeId], { ...orig, text }).then((blob) => {
        ws.send(JSON.stringify({ type: "edit", thread_id: activeId, message_id: id, blob }));
      });
    }
    cancelEdit();
    return true;
  }

  // Don't send while any attachment is still uploading — the send button is
  // disabled meanwhile, but Enter can still reach here. Bail so the typed text
  // is kept; the user sends once every chip resolves.
  if (pending.some((p) => p.loading)) return false;
  if (!text && !pending.length) return true;
  // The sender's user id rides inside the ciphertext (never as server metadata):
  // it's what lets your other devices recognise the message as yours.
  const payload = { name: session.name, text, ts: Date.now() };
  if (myUserId) payload.uid = myUserId;
  if (pending.length) {
    // The name/type/size ride inside the encrypted payload; strip local-only fields.
    payload.attachments = pending.map((a) => {
      const out = { id: a.id, name: a.name, type: a.type };
      if (a.w) out.w = a.w;
      if (a.h) out.h = a.h;
      if (a.size) out.size = a.size;
      return out;
    });
  }
  // Carry the reply link inside the encrypted payload (the server stays blind).
  if (replyingTo) payload.replyTo = replyingTo;
  clearPending();
  cancelReply();
  encrypt(threadKeys[activeId], payload).then((blob) => {
    ws.send(JSON.stringify({ type: "msg", thread_id: activeId, blob }));
  });
  return true;
}

// ---- mini-apps ----------------------------------------------------------
// Mini-app events ride the exact same encrypted-message path as chat: the app
// only produces a typed payload, and the transport wraps it with the same
// envelope (name/uid/ts) chat uses, encrypts to the thread key, and sends it.
setEmitTransport((threadId, event) => {
  const key = threadKeys[threadId];
  if (!key || !ws || ws.readyState !== WebSocket.OPEN) return Promise.resolve(false);
  const payload = { ...event, name: session.name, ts: Date.now() };
  if (myUserId) payload.uid = myUserId;
  return encrypt(key, payload).then((blob) => {
    ws.send(JSON.stringify({ type: "msg", thread_id: threadId, blob }));
    return true;
  });
});

// Scheduling transport (ctx.schedule / ctx.unschedule): encrypt the event NOW —
// the server holds only ciphertext + (thread, time) — and let it deliver the
// blob into the thread at the due moment, where it arrives as a normal message.
setScheduleTransport({
  schedule: async (threadId, event, whenMs) => {
    const key = threadKeys[threadId];
    if (!key) return null;
    const payload = { ...event, name: session.name, ts: Date.now() };
    if (myUserId) payload.uid = myUserId;
    const blob = await encrypt(key, payload);
    try {
      const r = await fetch("/api/schedule", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          token: session.token,
          thread_id: threadId,
          deliver_at: Math.floor(whenMs / 1000),
          blob,
        }),
      });
      if (!r.ok) return null;
      return (await r.json()).id || null;
    } catch {
      return null;
    }
  },
  cancel: async (sid) => {
    try {
      const r = await fetch(`/api/schedule/${encodeURIComponent(sid)}?token=${encodeURIComponent(session.token)}`, {
        method: "DELETE",
      });
      return r.ok;
    } catch {
      return false;
    }
  },
});

// The chat app's host bridge: everything that is a server mechanism or needs
// the keys/token rather than an event. Reactions/unsend/edit ride the exact WS
// frames the original feed sends (so author-verification and per-user dedupe
// apply identically); blobs, uploads, unfurls, and history pages reuse the
// original machinery — the app itself never touches crypto or tokens.
setChatAppHost({
  react: (threadId, messageId, emoji, on) => {
    if (!ws || ws.readyState !== WebSocket.OPEN) return false;
    ws.send(JSON.stringify({ type: on ? "react" : "unreact", thread_id: threadId, message_id: messageId, emoji }));
    return true;
  },
  del: (threadId, messageId) => {
    if (!ws || ws.readyState !== WebSocket.OPEN) return;
    ws.send(JSON.stringify({ type: "delete", thread_id: threadId, message_id: messageId }));
  },
  // Status pill for app-side actions (e.g. Copy) — reuses the classic feed's
  // toast so confirmations look identical to the original chat.
  toast: (msg) => toast(msg),
  // Re-encrypt the full payload (the app passes { ...orig, text }, exactly like
  // the original edit path) and send the original edit frame.
  edit: (threadId, messageId, payload) => {
    const key = threadKeys[threadId];
    if (!key || !ws || ws.readyState !== WebSocket.OPEN) return Promise.resolve(false);
    return encrypt(key, payload).then((blob) => {
      ws.send(JSON.stringify({ type: "edit", thread_id: threadId, message_id: messageId, blob }));
      return true;
    });
  },
  // Fetch + decrypt an attachment blob (cached object URL — same path the
  // original feed uses for thumbnails and downloads).
  loadBlob: (threadId, att) => loadBlob(att.id, threadId, att.type),
  upload: (threadId, file) => chatAppUpload(threadId, file),
  unfurl: async (url) => {
    try {
      return await (
        await fetch(`/api/unfurl?token=${encodeURIComponent(session.token)}&url=${encodeURIComponent(url)}`)
      ).json();
    } catch {
      return null;
    }
  },
  loadOlder: (threadId, beforeSid) => chatAppLoadOlder(threadId, beforeSid),
  // Mentions: the roster's (client-decrypted) display names, and the original
  // tap-a-mention member menu (Message them …).
  mentionNames: () => roster.map((e) => e.label).filter(Boolean),
  mention: (label, anchor) => {
    const entry = roster.find((e) => e.label === label);
    if (entry && entry.user_id !== myUserId) openMentionMenu(entry, anchor);
  },
  // Renderers gate the tappable @mention affordance on this so a self-mention
  // stays a plain bold chip (no link, no menu) — matching the classic feed.
  mentionable: (label) => {
    const entry = roster.find((e) => e.label === label);
    return !!entry && entry.user_id !== myUserId;
  },
  // Presentation facts the app needs to render the CLASSIC markup exactly:
  // sender names show only in groups; helper senders get the AI/BOT badge; the
  // hover icons are the same static in-code SVGs the original feed uses.
  isGroup: (threadId) => {
    const t = threads.find((x) => x.id === threadId);
    return !!t && t.kind === "group";
  },
  // Returns "ai" / "bot" for a helper sender's display name, null for a person.
  agentKind: (name) => {
    const e = roster.find((x) => x.is_agent && x.label === name);
    return e ? e.kind || "bot" : null;
  },
  // The empty-state intro for an app-thread's chat ("This is the start of your
  // chat history with To-do…") — the owning app's chatIntro, or null for a normal
  // chat (no intro).
  chatIntro: (threadId) => {
    const owner = threadApp[threadId];
    if (!owner) return null;
    const a = appByName(owner);
    return (a && a.chatIntro) || null;
  },
  icons: { reply: ICON_REPLY, edit: ICON_EDIT, react: ICON_REACT, trash: ICON_TRASH, x: ICON_X, play: ICON_PLAY, copy: ICON_COPY },
  // Helper-proposed one-tap action chips ("Switch to dark" …): whitelisted,
  // labelled, and run by the host — the app just mounts the returned row.
  actionChips: (actions) => {
    const chips = sanitizeActions(actions);
    return chips.length ? buildActionChips(chips) : null;
  },
  // Typeahead: the original candidate ranking (emoji + roster mentions) and the
  // original avatar element for mention rows — one source, identical results.
  typeaheadItems: (tok) => typeaheadItems(tok),
  taAvatar: (name, userId) => avatarEl(name, () => avatarFor(userId)),
  // Native shell (iOS/macOS webview) integration: whether we're embedded, the
  // channel back to the shell (reply banner / staged / error state), and the
  // registration point for the app's composer handlers — installNativeBridge
  // routes window.lchatNative through these when the lab is active.
  embed: !!embed,
  native: (msg) => nativePost(msg),
  registerNative: (handlers) => {
    chatAppNative = handlers;
  },
});

// The lab app's native-composer handlers (registered via the bridge when the
// app mounts in an embedded webview); null while original drives.
let chatAppNative = null;

// chatAppUpload stages one file for the chat app: the same downscale / extension
// allow-list / client-side encryption path as the original composer. On success
// it returns the attachment metadata that rides inside the encrypted payload; on
// failure it returns a reason string ("type" / "photo" / "size" / "generic") so
// the app can restore the original composer's three distinct error messages.
async function chatAppUpload(threadId, file) {
  const key = threadKeys[threadId];
  if (!key || !file) return "generic";
  const isImage = !!(file.type && file.type.startsWith("image/"));
  if (!isImage && !fileAllowed(file.name)) return "type";
  try {
    const post = async (bytes) => {
      const enc = await encryptBytes(key, bytes);
      const res = await fetch(`/api/upload?token=${encodeURIComponent(session.token)}`, { method: "POST", body: enc });
      if (!res.ok) throw new Error("upload");
      return (await res.json()).id;
    };
    if (isImage) {
      const { bytes, type, w, h } = await processImage(file);
      if (bytes.length > MAX_UPLOAD) return "photo";
      const id = await post(bytes);
      return { id, name: (file.name || "photo").replace(/\.[^.]+$/, "") + ".jpg", type, w, h };
    }
    const bytes = new Uint8Array(await file.arrayBuffer());
    if (bytes.length > MAX_UPLOAD) return "size";
    const id = await post(bytes);
    return { id, name: file.name || "file", type: fileMime(file.name, file.type), size: bytes.length };
  } catch {
    return "generic";
  }
}

// chatAppLoadOlder folds one older history page into the chat app (scroll-back
// pagination). Messages arrive ascending; each folds with its reactions and
// edited flag, and any mini-app events in the page fold to their own apps too.
// Returns how many messages the page held (0 = start of history).
async function chatAppLoadOlder(threadId, beforeSid) {
  const key = threadKeys[threadId];
  if (!key) return 0;
  let msgs = [];
  try {
    const r = await (
      await fetch(
        `/api/messages?token=${encodeURIComponent(session.token)}&thread=${encodeURIComponent(threadId)}&before=${beforeSid}&limit=100`,
      )
    ).json();
    msgs = r.messages || [];
  } catch {
    return 0;
  }
  for (const m of msgs) await chatAppFoldMessage(threadId, m);
  if (threadId === activeId) renderActiveSurfaces();
  return msgs.length;
}

// Ephemeral transport (ctx.emitEphemeral): same encryption as emit, but the
// envelope's `ephemeral` flag asks the server to relay-and-forget — no store,
// no push, no message id. Presence traffic only.
setEphemeralTransport((threadId, event) => {
  const key = threadKeys[threadId];
  if (!key || !ws || ws.readyState !== WebSocket.OPEN) return Promise.resolve(false);
  const payload = { ...event, name: session.name, ts: Date.now() };
  if (myUserId) payload.uid = myUserId;
  return encrypt(key, payload).then((blob) => {
    ws.send(JSON.stringify({ type: "msg", thread_id: threadId, blob, ephemeral: true }));
    return true;
  });
});

// ---- app state snapshots (thread_state) ----------------------------------
// The fold source is the encrypted event log, but the client only holds the
// last ~100 messages — so folded app state is periodically saved as ONE
// encrypted blob per thread (slot "apps": { states, upTo }) and re-seeded on
// open. Version-checked writes stop two devices clobbering each other; on a
// conflict we just drop ours (the winner's snapshot + a refold converge).

const appStateVersion = {}; // threadId → last seen thread_state version

async function loadAppSnapshot(threadId) {
  const key = threadKeys[threadId];
  if (!key) return null;
  try {
    const r = await fetch(
      `/api/threads/${encodeURIComponent(threadId)}/state?token=${encodeURIComponent(session.token)}&slot=apps`,
    );
    if (!r.ok) return null;
    const { blob, version } = await r.json();
    appStateVersion[threadId] = version || 0;
    if (!blob) return null;
    return await decrypt(key, blob);
  } catch {
    return null;
  }
}

// seedAppState loads a thread's snapshot and folds forward from its horizon, so
// app state covers the FULL history even when the feed window doesn't. Fold-only
// (no DOM): the feed build that follows re-reads recent messages, and foldEvent's
// per-message-id dedup makes the overlap harmless. Called on each fresh fold
// build (right after resetThread); seedThread itself is a no-op if the thread
// already has live folded state.
async function seedAppState(threadId) {
  if (!threadKeys[threadId]) return;
  const snap = await loadAppSnapshot(threadId);
  if (!snap || !snap.states) return;
  seedAppThread(threadId, snap.states, snap.upTo || 0);
  // Catch up: fold events the snapshot doesn't cover. Pages of 200, bounded —
  // a thread that somehow accrued more unfolded pages just waits for next open.
  let after = snap.upTo || 0;
  for (let page = 0; page < 20; page++) {
    let msgs = [];
    try {
      const r = await (
        await fetch(
          `/api/messages?token=${encodeURIComponent(session.token)}&thread=${encodeURIComponent(threadId)}&after=${after}&limit=200`,
        )
      ).json();
      msgs = r.messages || [];
    } catch {
      return;
    }
    for (const m of msgs) {
      after = Math.max(after, m.id);
      try {
        const data = await decrypt(threadKeys[threadId], m.blob);
        if (isAppType(data.type)) foldEvent(threadId, data, { id: m.id, ts: data.ts });
      } catch {}
    }
    if (msgs.length < 200) break;
  }
}

// Persist a fresh snapshot when folds made new state (debounced by apps.js).
setStateSaver(async (threadId) => {
  const key = threadKeys[threadId];
  if (!key) return;
  const snap = takeSnapshot(threadId);
  if (!snap) return;
  try {
    const blob = await encrypt(key, snap);
    const r = await fetch(`/api/threads/${encodeURIComponent(threadId)}/state`, {
      method: "PUT",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token, slot: "apps", blob, version: appStateVersion[threadId] || 0 }),
    });
    if (r.ok) {
      appStateVersion[threadId] = (await r.json()).version || 0;
    } else if (r.status === 409) {
      // Another device saved first. Refresh our version so the NEXT save (after
      // future folds) wins; their snapshot + our refold converge regardless.
      const g = await fetch(
        `/api/threads/${encodeURIComponent(threadId)}/state?token=${encodeURIComponent(session.token)}&slot=apps`,
      );
      if (g.ok) appStateVersion[threadId] = (await g.json()).version || 0;
    }
  } catch {}
});

setToast((msg) => toast(msg));
// An unknown command ("/blahblah") is answered by a bot, private + in place.
// Attribute it to Eleven if present, else any AI agent, else any bot; null when
// there's no bot to name (the reply then reads as a plain "only visible to you").
setDefaultBot(() => {
  const e =
    roster.find((x) => x.is_agent && /eleven/i.test(x.label || "")) ||
    roster.find((x) => x.is_agent && x.kind === "ai") ||
    roster.find((x) => x.is_agent);
  return e ? { name: e.label, kind: e.kind || "bot" } : null;
});

// createAppThread makes a personal app's single-member thread: a `self` thread
// whose name_blob is the ENCRYPTED app id, wrapped only to us. The server sees
// just another opaque self thread — it never learns which app it hosts.
async function createAppThread(appName) {
  const me = roster.find((e) => e.user_id === myUserId);
  if (!me || !me.public_key) return null;
  const { key, b64 } = await generateKey();
  const wrapped = await wrapThreadKey(b64, me.public_key);
  const name_blob = await encrypt(key, { app: appName });
  const r = await (
    await fetch("/api/threads", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token, kind: "self", name_blob, members: [{ user_id: myUserId, wrapped }] }),
    })
  ).json();
  if (!r.thread_id) return null;
  threadKeys[r.thread_id] = key;
  threadKeyB64[r.thread_id] = b64;
  threadApp[r.thread_id] = appName;
  const a = appByName(appName);
  threadName[r.thread_id] = a ? a.title || a.name : appName;
  await loadThreads();
  renderThreadList();
  return r.thread_id;
}

// resolveAppThread returns the user's thread for a personal app, creating it on
// first use. The in-flight guard stops a fast double "/todo" spawning two.
const appThreadInflight = {};
async function resolveAppThread(appName) {
  for (const id in threadApp) if (threadApp[id] === appName) return id;
  if (appThreadInflight[appName]) return appThreadInflight[appName];
  const p = createAppThread(appName).finally(() => delete appThreadInflight[appName]);
  appThreadInflight[appName] = p;
  return p;
}
setAppThreadResolver(resolveAppThread);
// "View <app>" (an action chip on a command reply) opens the app's thread with its
// Interface in view. On desktop the default split already shows it beside the chat;
// on a narrow/mobile layout, switch to the Interface pane so the list is what shows.
setThreadOpener((id) => {
  if (threadApp[id] && appWantsChatView(threadApp[id]) && matchMedia("(max-width: 720px)").matches) appThreadView[id] = "interface";
  if (id === activeId) {
    applyAppThreadView(id);
    paintViewToggle(id);
  } else {
    openThread(id);
  }
});

// "App mode": the app renders full-pane; the chat feed / composer / shared-app
// panel are hidden (an app-thread has no chat feed).
function setAppThreadMode(on) {
  const tv = document.getElementById("thread-view");
  if (tv) tv.classList.toggle("app-mode", on);
}

// The chat mini-app (web/static/apps/chat.js) is the DEFAULT chat experience:
// group/DM threads render it full-pane. The original feed remains available
// per device — ⋮ menu → "Use original chat", or
//   localStorage.setItem("lchat-original-chat", "1")
// — and the native shell can pin its webview to it by setting originalChat on
// the injected __lchatEmbed config. Both feeds speak one protocol, so mixed
// groups interoperate seamlessly.
const useOriginalChat = embed ? !!embed.originalChat : localStorage.getItem("lchat-original-chat") === "1";
function chatAppFor(id) {
  if (useOriginalChat || threadApp[id]) return null;
  const t = threads.find((x) => x.id === id);
  if (!t || (t.kind !== "group" && t.kind !== "dm")) return null;
  // A pending DM (invitee not joined) still renders the chat app — its pane is
  // just hidden behind the waiting-card banner (see .thread-view.waiting in
  // style.css), same as the original feed/composer always were.
  return "chat";
}

// chatAppFoldMessage folds one stored message into the chat app: the payload (or a
// mini-app event to its own app), plus the server-side trimmings (reactions,
// edited flag). Shared by history open, scroll-back pages, and reconnect
// catch-up; foldEvent's per-message-id dedupe makes repeats no-ops.
async function chatAppFoldMessage(threadId, m) {
  try {
    const data = await decrypt(threadKeys[threadId], m.blob);
    if (isAppType(data.type)) {
      foldEvent(threadId, data, { id: m.id, ts: data.ts });
      return;
    }
    if (data.type || (!data.text && !data.attachments)) return;
    foldHostEvent(threadId, "chat", { ...data, type: "chat.msg" }, { id: m.id, ts: data.ts || m.created_at * 1000 });
    if (m.reactions && m.reactions.length) {
      foldHostEvent(threadId, "chat", { type: "chat.react", msgId: m.id, reactions: m.reactions });
    }
    if (m.edited_at) foldHostEvent(threadId, "chat", { type: "chat.edit", msgId: m.id });
  } catch {}
}
// The app the active thread renders full-pane, if any: a personal app-thread's
// own app, or the chat app (the default chat experience).
function activeAppFor(id) {
  return threadApp[id] || chatAppFor(id);
}

// Whether a thread has a bot/agent member — gates the bot slash-commands (/help,
// /theme, …) in the "/" typeahead to threads where a bot can actually answer them.
function threadHasBot(id) {
  const t = threads.find((x) => x.id === id);
  if (!t) return false;
  return (t.members || []).some((uid) => {
    const e = roster.find((r) => r.user_id === uid);
    return e && e.is_agent;
  });
}

// The app to RENDER for a thread, honouring its chosen view: an app-thread
// defaults to the chat view (a DM with its bot), or its own interactive UI in the
// "interface" view; a normal group/dm renders the chat app. null = no full-pane.
function renderAppFor(id) {
  const owner = threadApp[id];
  if (owner) {
    // Takeover (no chatMessage): the app's own interface IS the thread, always.
    // Companion: the chat view by default, its interface in the "interface" view.
    if (!appWantsChatView(owner)) return owner;
    return appThreadView[id] === "interface" ? owner : "chat";
  }
  return chatAppFor(id);
}

// Fold one of an app-thread's own events into the chat view. The app's
// chatMessage() turns the event into either a bot MESSAGE (a string → a bubble
// "from" the app, e.g. a reminder firing) or an ACTION (return { text, action:true }
// → a centered /me-style line, e.g. "added 'milk'"). No text → nothing (e.g. a
// housekeeping event). uid app:<name> so a bubble renders as the bot's, on the left.
function foldAppEventBubble(threadId, ownerApp, event, meta) {
  const owner = appByName(ownerApp);
  const line = owner && owner.chatMessage ? owner.chatMessage(event) : null;
  const text = typeof line === "string" ? line : line && line.text;
  if (!text) return;
  foldHostEvent(
    threadId,
    "chat",
    {
      type: "chat.msg",
      name: owner.title || ownerApp,
      text,
      uid: "app:" + ownerApp,
      ts: event.ts || (meta && meta.ts) || Date.now(),
      action: typeof line === "object" && !!line.action,
    },
    meta,
  );
}

// Fold one stored message of an app-thread for BOTH views at once: the owning
// app's state (App view) and a bot bubble (Chat view). A plain untyped note you
// typed in the chat view folds as an ordinary chat message.
async function foldAppThreadMessage(threadId, ownerApp, m) {
  try {
    const data = await decrypt(threadKeys[threadId], m.blob);
    if (isAppType(data.type)) {
      foldEvent(threadId, data, { id: m.id, ts: data.ts });
      foldAppEventBubble(threadId, ownerApp, data, { id: m.id, ts: data.ts });
    } else if (!data.type && (data.text || data.attachments)) {
      foldHostEvent(threadId, "chat", { ...data, type: "chat.msg" }, { id: m.id, ts: data.ts });
    }
  } catch {}
}

// Fetch a thread's full message history (oldest→newest), paginating older pages.
// For app-threads only — their logs are bounded, and the Chat view needs every
// event to reconstruct its action-line history. Capped so a runaway thread can't
// stall the open. Returns null if the open was superseded (thread switched).
async function fetchAllThreadMessages(id, gen, cap = 2000) {
  const all = [];
  let before = 0; // 0 → the most recent page
  for (let page = 0; page < cap / 200; page++) {
    const q = before ? `&before=${before}&limit=200` : "&limit=200";
    const r = await (
      await fetch(`/api/messages?token=${encodeURIComponent(session.token)}&thread=${encodeURIComponent(id)}${q}`)
    ).json();
    if (gen !== openSeq) return null;
    const msgs = r.messages || [];
    if (!msgs.length) break;
    all.unshift(...msgs); // each page is ascending; older pages prepend → ascending overall
    if (msgs.length < 200) break; // reached the start of history
    before = msgs[0].id; // oldest id of this page
  }
  return all;
}

// Open an app full-pane: fold the thread's event log and render. Used for
// personal app-threads (their own dedicated log) and chat-app threads (where
// original, untyped messages are folded in synthetically as chat.msg — they
// predate typed events). getState() is exactly this fold — one source of
// truth, no separate state store.
async function openAppThreadView(id, gen, appName = threadApp[id], ownerApp = null) {
  setAppThreadMode(true);
  const pane = document.getElementById("app-pane");
  if (!pane) return;

  // A COMPANION app-thread (its app has a chatMessage hook): two Views of ONE
  // folded log — the Chat pane + the app's Interface pane. Both mount; CSS shows
  // them split (desktop) or one-at-a-time (mobile). Its log is small and stays
  // live through WS, so re-render from state on each open (no park cache); fetch
  // history only the first time. A TAKEOVER app (no chatMessage) skips this and
  // falls through to the single-pane path below — its interface fills the thread.
  if (ownerApp && appWantsChatView(ownerApp)) {
    const iface = document.getElementById("interface-pane");
    if (!(appPaneCache[id] && appPaneCache[id].loaded)) {
      pane.textContent = "";
      if (iface) iface.textContent = "";
      resetThread(id);
      await seedAppState(id); // snapshot → the Interface list, fast
      if (gen !== openSeq) return;
      try {
        // The Chat view is a record of EVERY interaction, so fold the whole event
        // log (not just the recent window) into action lines — otherwise older
        // adds, compacted into the snapshot, would be missing from the history.
        const all = await fetchAllThreadMessages(id, gen);
        if (gen !== openSeq || !all) return;
        for (const m of all) await foldAppThreadMessage(id, ownerApp, m);
      } catch (e) {
        console.error("open app-thread", e);
      }
      appPaneCache[id] = { root: null, scrollTop: null, loaded: true };
    }
    if (gen !== openSeq) return;
    pane.textContent = "";
    renderMiniApp(id, "chat", pane); // Chat view
    if (iface) {
      iface.textContent = "";
      renderMiniApp(id, ownerApp, iface); // Interface view
    }
    applyAppThreadView(id);
    return;
  }

  // Single-pane full-surface path — the chat-app thread (group/dm) AND a takeover
  // app-thread (a personal app with no chat view). The instant park/restore cache
  // makes reopening flash-free. A chat-app thread folds its untyped messages
  // synthetically as chat.msg; a takeover app folds only its OWN typed events into
  // state — getState() is exactly that fold, one source of truth, no separate store.
  const cached = appPaneCache[id];
  if (cached && cached.loaded && cached.root) {
    pane.replaceChildren(cached.root);
    cached.root = null;
    const feed = pane.querySelector(".chatapp-feed");
    if (feed && cached.scrollTop != null) feed.scrollTop = cached.scrollTop;
    renderMiniApp(id, appName, pane);
    if (chatAppFor(id)) catchUpActiveMessages();
    return;
  }
  pane.textContent = "";
  resetThread(id);
  await seedAppState(id);
  if (gen !== openSeq) return;
  try {
    const r = await (
      await fetch(`/api/messages?token=${encodeURIComponent(session.token)}&thread=${encodeURIComponent(id)}`)
    ).json();
    if (gen !== openSeq) return;
    for (const m of r.messages || []) {
      // The chat app consumes the classic protocol (chatAppFoldMessage folds each
      // message with its server-side trimmings); a takeover app-thread folds only
      // its own typed events into state.
      if (appName === "chat") await chatAppFoldMessage(id, m);
      else {
        try {
          const data = await decrypt(threadKeys[id], m.blob);
          if (isAppType(data.type)) foldEvent(id, data, { id: m.id, ts: data.ts });
        } catch {}
      }
    }
    if (gen !== openSeq) return;
    renderMiniApp(id, appName, pane);
    appPaneCache[id] = { root: null, scrollTop: null, loaded: true };
  } catch (e) {
    console.error("open app-thread", e);
  }
}

// Reflect an app-thread's chosen view as a class on the thread view: the split CSS
// keys off `.iface` (Interface selected) — desktop hides the chat pane, mobile
// swaps the visible pane.
function applyAppThreadView(id) {
  const tv = document.getElementById("thread-view");
  if (!tv) return;
  // A data-attribute drives the split CSS across the three views (chat | split |
  // interface). A COMPANION app-thread defaults to split; a normal chat OR a
  // takeover app-thread has NO view attribute (→ the single pane fills, the empty
  // interface pane hides), so neither can inherit a stale one.
  if (threadApp[id] && appWantsChatView(threadApp[id])) tv.dataset.appView = appThreadView[id] || "split";
  else delete tv.dataset.appView;
}

// Re-draw whatever the active thread hosts: an app full-pane (personal
// app-thread or the chat app), or the shared-app panel above a normal chat feed.
// Called after each folded event.
function renderActiveSurfaces() {
  const owner = threadApp[activeId];
  if (owner) {
    if (appWantsChatView(owner)) {
      // Companion: both Views live off the same folded log — redraw each pane.
      renderMiniApp(activeId, "chat", document.getElementById("app-pane"));
      const iface = document.getElementById("interface-pane");
      if (iface) renderMiniApp(activeId, owner, iface);
    } else {
      // Takeover: the app owns the single pane; there's no chat view to redraw.
      renderMiniApp(activeId, owner, document.getElementById("app-pane"));
    }
    return;
  }
  const appName = renderAppFor(activeId);
  if (appName) renderMiniApp(activeId, appName, document.getElementById("app-pane"));
  else renderSurfaces(activeId, document.getElementById("app-surface"));
}

// The id of your most recent message that's still editable (yours, has text, and
// within the edit window), or null. Drives ↑-to-edit. Message ids are ascending.
function lastEditableMine() {
  let best = null;
  for (const [id, d] of Object.entries(msgData)) {
    if (d.mine && d.data && d.data.text && Date.now() - d.createdAt * 1000 < EDIT_WINDOW_MS) {
      const n = Number(id);
      if (best === null || n > best) best = n;
    }
  }
  return best;
}

// Enter edit mode: load the message text into the composer with an "Editing" banner.
function startEdit(msgId) {
  const d = msgData[msgId];
  if (!d || !d.data) return;
  cancelReply(); // editing and replying are mutually exclusive
  editing = msgId;
  const text = document.getElementById("text");
  text.value = d.data.text || "";
  text.dispatchEvent(new Event("input")); // resize + reveal send button
  text.focus();
  const banner = document.getElementById("composer-edit");
  banner.textContent = "Editing message";
  const x = document.createElement("button");
  x.className = "banner-x";
  x.type = "button";
  x.textContent = "×";
  x.onclick = cancelEdit;
  banner.appendChild(x);
  banner.classList.remove("hidden");
  // Native shell: the web composer + banner above are display:none in embed mode,
  // so hand the original text to the native composer and let it show its own
  // "Editing" banner (mirrors the reply bridge). A native send then hits the
  // editing path in sendMessage just like the web composer would.
  if (embed) nativePost({ editing: { text: d.data.text || "" } });
}

function cancelEdit() {
  editing = null;
  const banner = document.getElementById("composer-edit");
  if (banner) {
    banner.textContent = "";
    banner.classList.add("hidden");
  }
  const text = document.getElementById("text");
  if (text && document.activeElement === text) {
    text.value = "";
    text.dispatchEvent(new Event("input"));
  }
  if (embed) nativePost({ editing: null });
}

// Unsend a message (server deletes it for everyone if we're the author).
function deleteMessage(msgId) {
  if (!ws || ws.readyState !== WebSocket.OPEN || !activeId) return;
  if (editing === msgId) cancelEdit(); // don't keep editing a message we're deleting
  ws.send(JSON.stringify({ type: "delete", thread_id: activeId, message_id: msgId }));
}

// ---- attachments (images + files) ---------------------------------------

// Downscale + re-encode an image in-browser (caps the long edge, strips EXIF/GPS).
async function processImage(file, maxDim = MAX_IMAGE_DIM) {
  const bitmap = await createImageBitmap(file);
  const scale = Math.min(1, maxDim / Math.max(bitmap.width, bitmap.height));
  const w = Math.round(bitmap.width * scale);
  const h = Math.round(bitmap.height * scale);
  const canvas = document.createElement("canvas");
  canvas.width = w;
  canvas.height = h;
  canvas.getContext("2d").drawImage(bitmap, 0, 0, w, h);
  const out = await new Promise((res) => canvas.toBlob(res, "image/jpeg", 0.85));
  return { bytes: new Uint8Array(await out.arrayBuffer()), type: "image/jpeg", w, h };
}

// Stage one attachment. Several can ride a single message, so each gets its own
// entry in `pending` with a local uid; the entry shows a loading chip until its
// upload resolves, then becomes a thumbnail (image) or a file chip.
async function addAttachment(file) {
  if (!activeId || !file) return;
  const isImage = !!(file.type && file.type.startsWith("image/"));
  // Images take the downscale/re-encode path; other files must pass the
  // extension allowlist (the safety guard — executables/scripts have no entry).
  if (!isImage && !fileAllowed(file.name)) {
    alert("That file type isn't supported. You can share images, PDFs, text, CSV, JSON, and Office documents.");
    return;
  }
  const entry = { uid: ++attachSeq, isImage, loading: true, name: file.name || (isImage ? "photo" : "file") };
  pending.push(entry);
  renderPreview();
  updateSendVisibility();
  try {
    if (isImage) {
      const { bytes, type, w, h } = await processImage(file);
      if (bytes.length > MAX_UPLOAD) throw new Error("too big");
      entry.id = await uploadBytes(bytes);
      Object.assign(entry, { type, w, h, name: (file.name || "photo").replace(/\.[^.]+$/, "") + ".jpg" });
    } else {
      const bytes = new Uint8Array(await file.arrayBuffer());
      if (bytes.length > MAX_UPLOAD) throw new Error("too big");
      entry.id = await uploadBytes(bytes);
      // The name/type/size ride inside the encrypted message, never as server
      // metadata — the blob is opaque ciphertext.
      Object.assign(entry, { type: fileMime(file.name, file.type), size: bytes.length });
    }
    entry.loading = false;
    renderPreview();
    updateSendVisibility();
  } catch (e) {
    console.error(e);
    pending = pending.filter((p) => p !== entry);
    renderPreview();
    updateSendVisibility();
    const msg = isImage ? "Couldn't add that photo. Try a smaller one." : `Couldn't add that file (max ${formatBytes(MAX_UPLOAD)}).`;
    // alert() is invisible inside the native shell's webview — post it instead.
    if (embed) nativePost({ error: msg });
    else alert(msg);
  }
}

// Encrypt bytes with the active thread key and upload them; returns the blob id.
async function uploadBytes(bytes) {
  const enc = await encryptBytes(threadKeys[activeId], bytes);
  const res = await fetch(`/api/upload?token=${encodeURIComponent(session.token)}`, { method: "POST", body: enc });
  if (!res.ok) throw new Error("upload");
  const { id } = await res.json();
  return id;
}

function renderPreview() {
  // Tell the native shell an attachment is (un)staged, so its send button enables.
  if (embed) nativePost({ staged: pending.length > 0 });
  const preview = document.getElementById("composer-preview");
  preview.textContent = "";
  if (!pending.length) {
    preview.classList.add("hidden");
    return;
  }
  preview.classList.remove("hidden");
  for (const entry of pending) preview.appendChild(buildPreviewTile(entry));
}

// One staged attachment as a removable chip: a spinner while uploading, then an
// image thumbnail or a file chip. Each chip carries its own remove button.
function buildPreviewTile(entry) {
  const chip = document.createElement("div");
  chip.className = "preview-chip";
  if (entry.loading) {
    const spin = document.createElement("span");
    spin.className = "preview-spinner";
    spin.setAttribute("aria-hidden", "true");
    const label = document.createElement("span");
    label.className = "preview-name";
    label.textContent = entry.isImage ? "Adding photo…" : "Adding file…";
    chip.append(spin, label);
  } else if (entry.isImage) {
    const img = document.createElement("img");
    img.alt = entry.name || "photo";
    loadBlob(entry.id).then((url) => url && (img.src = url));
    chip.appendChild(img);
  } else {
    const icon = document.createElement("span");
    icon.className = "preview-file";
    icon.textContent = fileIcon(entry.name);
    const name = document.createElement("span");
    name.className = "preview-name";
    name.textContent = entry.name || "file";
    chip.append(icon, name);
  }
  const x = document.createElement("button");
  x.className = "preview-remove";
  x.type = "button";
  x.setAttribute("aria-label", "Remove attachment");
  x.innerHTML = ICON_X; // static in-code SVG
  x.onclick = () => removeAttachment(entry.uid);
  chip.appendChild(x);
  return chip;
}

function removeAttachment(uid) {
  pending = pending.filter((p) => p.uid !== uid);
  renderPreview();
  updateSendVisibility();
}

function clearPending() {
  pending = [];
  if (embed) nativePost({ staged: false });
  const preview = document.getElementById("composer-preview");
  if (preview) {
    preview.textContent = "";
    preview.classList.add("hidden");
  }
}

// The send button shows when there's text or any staged attachment, but stays
// disabled until every attachment has finished uploading — so a still-uploading
// file can't be silently dropped from the message.
function updateSendVisibility() {
  const text = document.getElementById("text");
  const sendBtn = document.getElementById("send-btn");
  if (!text || !sendBtn) return;
  sendBtn.hidden = text.value.trim() === "" && pending.length === 0;
  // Disabled while an attachment is still uploading, or while the socket is down
  // (a send would be silently dropped) — greyed via .send-btn:disabled in CSS.
  sendBtn.disabled = pending.some((p) => p.loading) || !wsConnected;
}

// Fetch + decrypt a blob (with the active thread's key), cached as an object URL.
// `type` (optional) sets the Blob's MIME so non-image files open/download right.
async function loadBlob(id, threadId = activeId, type) {
  if (blobURLs[id]) return blobURLs[id];
  const key = threadKeys[threadId];
  if (!key) return null;
  try {
    const buf = new Uint8Array(
      await (await fetch(`/api/blob/${encodeURIComponent(id)}?token=${encodeURIComponent(session.token)}`)).arrayBuffer()
    );
    const plain = await decryptBytes(key, buf);
    const url = URL.createObjectURL(new Blob([plain], type ? { type } : undefined));
    blobURLs[id] = url;
    return url;
  } catch {
    return null;
  }
}

// A download chip for a non-image attachment: icon + name + size. The bytes are
// fetched + decrypted lazily; clicking downloads the file under its real name.
// textContent only — never innerHTML on the attacker-controlled name.
function buildFileCard(a, threadId) {
  const card = document.createElement("a");
  card.className = "file-chip";
  card.href = "#";
  card.download = a.name || "file";
  const icon = document.createElement("span");
  icon.className = "file-icon";
  icon.textContent = fileIcon(a.name);
  const meta = document.createElement("span");
  meta.className = "file-meta";
  const nm = document.createElement("span");
  nm.className = "file-name";
  nm.textContent = a.name || "file";
  meta.appendChild(nm);
  if (a.size) {
    const sz = document.createElement("span");
    sz.className = "file-sub";
    sz.textContent = formatBytes(a.size);
    meta.appendChild(sz);
  }
  card.appendChild(icon);
  card.appendChild(meta);
  // Don't follow the placeholder "#" href if tapped before the blob is ready.
  card.addEventListener("click", (e) => {
    if (card.getAttribute("href") === "#") e.preventDefault();
  });
  loadBlob(a.id, threadId, a.type).then((url) => {
    if (url) card.href = url;
  });
  return card;
}

function openLightbox(url, source) {
  const reduceMotion = matchMedia("(prefers-reduced-motion: reduce)").matches;
  const back = document.createElement("div");
  back.className = "lightbox";
  // The dark backing is a separate layer so we can dim it by animating *opacity*
  // (composited on the GPU, no repaint) instead of recomputing its color per move.
  const backdrop = document.createElement("div");
  backdrop.className = "lightbox-backdrop";
  backdrop.style.opacity = "0"; // faded in by the open animation
  const img = document.createElement("img");
  img.src = url;
  img.draggable = false;
  img.style.visibility = "hidden"; // stays hidden until laid out, so the fly-in has no flash
  back.appendChild(backdrop);
  back.appendChild(img);

  let tapTimer = 0; // pending single-tap-to-close, cancelled by a 2nd tap or a drag/pinch
  let closing = false;
  const close = () => {
    clearTimeout(tapTimer);
    back.remove();
    document.removeEventListener("keydown", onKey);
  };
  const onKey = (e) => {
    if (e.key === "Escape") animateClose();
  };
  // Tapping empty space (not the photo) closes — unless a gesture just ran, whose
  // synthesized click we swallow.
  back.addEventListener("click", (e) => {
    if (e.target === img) return;
    if (suppressBackdropClick) {
      suppressBackdropClick = false;
      return;
    }
    animateClose();
  });
  document.addEventListener("keydown", onKey);
  document.body.appendChild(back);

  // The photo's rounding is a fixed CSS radius, but the FLIP scales it — so a naive
  // fly-out lands on a corner radius that doesn't match the thumbnail underneath it
  // (a message's rounded corner, or a circular avatar) and snaps at the end. We
  // animate border-radius across the transition so the corners line up at both
  // ends: the source's radius at the thumbnail, the CSS radius at rest. Since the
  // transform scales the element, the CSS radius that *renders* as `r` at scale `s`
  // is `r / s`.
  const restRadius = parseFloat(getComputedStyle(img).borderTopLeftRadius) || 8;
  const sourceRadius = (rect) => {
    if (!source) return restRadius;
    const raw = getComputedStyle(source).borderTopLeftRadius;
    const r = raw.endsWith("%") ? (parseFloat(raw) / 100) * Math.min(rect.width, rect.height) : parseFloat(raw);
    return r || 0;
  };

  // --- gesture state -------------------------------------------------------
  // One transform drives everything: translate3d + rotate + scale (GPU-composited).
  // A single finger at 1× flick-dismisses; two fingers pinch-zoom-and-rotate about
  // their midpoint; one finger while zoomed pans; double-tap toggles zoom.
  const MIN_SCALE = 1;
  const MAX_SCALE = 5;
  const TAP_MS = 280; // double-tap window / lone-tap dismiss delay
  let scale = 1;
  let tx = 0;
  let ty = 0;
  let rot = 0; // rotation °: free during a pinch (springs upright), or a 1× drag tumble
  let mode = ""; // "drag" (1× dismiss) | "pan" (zoomed) | "pinch"
  let pinched = false; // did this gesture involve a pinch? if so it settles, never dismisses
  let suppressBackdropClick = false;
  let raf = 0;

  // The image's at-rest centre in screen coords — the anchor for all zoom math and
  // the fly-in/out target. Measured whenever we sit at the identity transform.
  let baseCX = 0;
  let baseCY = 0;
  let haveBase = false;
  const setBase = () => {
    const r = img.getBoundingClientRect();
    baseCX = r.left + r.width / 2;
    baseCY = r.top + r.height / 2;
    haveBase = true;
  };
  const ensureBase = () => {
    if (scale === 1 && tx === 0 && ty === 0) setBase();
  };

  const pointers = new Map(); // pointerId -> {x, y}
  // single-finger drag/pan tracking
  let sx = 0;
  let sy = 0;
  let panStartTx = 0;
  let panStartTy = 0;
  let lastX = 0;
  let lastY = 0;
  let lastT = 0;
  let vx = 0;
  let vy = 0;
  let moved = false;
  // pinch anchors (captured when the second finger lands)
  let pinchStartDist = 0;
  let pinchStartScale = 1;
  let pinchStartAngle = 0;
  let pinchStartRot = 0;
  let pinchVX = 0;
  let pinchVY = 0;
  // double-tap tracking
  let lastTapT = 0;
  let lastTapX = 0;
  let lastTapY = 0;

  const render = () => {
    raf = 0;
    let t = `translate3d(${tx}px, ${ty}px, 0)`;
    if (rot) t += ` rotate(${rot}deg)`;
    if (scale !== 1) t += ` scale(${scale})`;
    img.style.transform = t;
    // The backdrop only dims while dragging a 1× image toward dismissal.
    backdrop.style.opacity =
      mode === "drag" && !pinched ? String(Math.max(0, 1 - Math.hypot(tx, ty) / 700)) : "1";
  };
  const schedule = () => {
    if (!raf) raf = requestAnimationFrame(render);
  };

  // Fly the photo up from the thumbnail it was opened from, then ease to rest
  // (a FLIP / shared-element transition). Runs once the image has a size.
  let openStarted = false;
  const runOpenAnim = () => {
    if (openStarted) return;
    openStarted = true;
    img.style.visibility = "";
    setBase();
    const S = source && source.getBoundingClientRect();
    if (!haveBase || !img.clientWidth || !S || !S.width || reduceMotion) {
      backdrop.style.transition = reduceMotion ? "" : "opacity 0.2s";
      backdrop.style.opacity = "1"; // no thumbnail to fly from — just appear
      return;
    }
    const s = Math.max(S.width / img.clientWidth, S.height / img.clientHeight);
    const fromX = S.left + S.width / 2 - baseCX;
    const fromY = S.top + S.height / 2 - baseCY;
    img.style.transition = "none";
    img.style.transform = `translate3d(${fromX}px, ${fromY}px, 0) scale(${s})`;
    img.style.borderRadius = sourceRadius(S) / s + "px"; // match the thumbnail's rounding to start
    void img.offsetWidth; // reflow so the changes below animate from here
    img.style.transition = "transform 0.3s cubic-bezier(0.2,0.8,0.2,1), border-radius 0.3s ease";
    img.style.transform = "translate3d(0,0,0)";
    img.style.borderRadius = restRadius + "px";
    backdrop.style.transition = "opacity 0.3s";
    backdrop.style.opacity = "1";
  };
  if (img.complete && img.naturalWidth) runOpenAnim();
  else {
    img.addEventListener("load", runOpenAnim, { once: true });
    img.addEventListener("error", runOpenAnim, { once: true });
  }

  // Reverse of the fly-in: shrink the photo back onto its thumbnail, then remove.
  // Used by taps / Escape / backdrop closes; a fling instead hurls it off-screen.
  const animateClose = () => {
    if (closing) return;
    closing = true;
    clearTimeout(tapTimer);
    if (raf) {
      cancelAnimationFrame(raf);
      raf = 0;
    }
    const S = source && source.getBoundingClientRect();
    if (!haveBase || !S || !S.width || reduceMotion) return close();
    const s = Math.max(S.width / img.clientWidth, S.height / img.clientHeight);
    const toX = S.left + S.width / 2 - baseCX;
    const toY = S.top + S.height / 2 - baseCY;
    img.style.transition = "transform 0.28s cubic-bezier(0.4,0,0.2,1), border-radius 0.28s ease";
    img.style.transform = `translate3d(${toX}px, ${toY}px, 0) scale(${s})`;
    img.style.borderRadius = sourceRadius(S) / s + "px"; // shrink to the thumbnail's rounding, no snap
    backdrop.style.transition = "opacity 0.28s";
    backdrop.style.opacity = "0";
    setTimeout(close, 300);
  };

  // Keep the transformed image within reach of the viewport when zoomed.
  const clampPan = () => {
    const maxX = Math.max(0, (img.clientWidth * scale - window.innerWidth) / 2 + 20);
    const maxY = Math.max(0, (img.clientHeight * scale - window.innerHeight) / 2 + 20);
    tx = Math.max(-maxX, Math.min(maxX, tx));
    ty = Math.max(-maxY, Math.min(maxY, ty));
  };

  // Animate to a target scale anchored at a screen point (double-tap). Zooming
  // out always recentres.
  const zoomTo = (target, cx, cy) => {
    if (raf) {
      cancelAnimationFrame(raf);
      raf = 0;
    }
    if (target <= MIN_SCALE) {
      scale = 1;
      tx = 0;
      ty = 0;
    } else {
      const vX = (cx - baseCX - tx) / scale;
      const vY = (cy - baseCY - ty) / scale;
      scale = Math.min(MAX_SCALE, target);
      tx = cx - baseCX - scale * vX;
      ty = cy - baseCY - scale * vY;
      clampPan();
    }
    rot = 0;
    img.style.transition = "transform 0.25s cubic-bezier(0.2,0.8,0.2,1)";
    img.style.transform = scale === 1 ? "translate3d(0,0,0)" : `translate3d(${tx}px, ${ty}px, 0) scale(${scale})`;
    backdrop.style.transition = "opacity 0.25s";
    backdrop.style.opacity = "1";
  };

  // Ease back to the identity transform (1×, centred, upright).
  const springBack = () => {
    scale = 1;
    tx = 0;
    ty = 0;
    rot = 0;
    img.style.transition = "transform 0.28s cubic-bezier(0.2,0.9,0.2,1)";
    img.style.transform = "translate3d(0,0,0)";
    backdrop.style.transition = "opacity 0.28s";
    backdrop.style.opacity = "1";
  };

  // Settle a still-zoomed image: keep the zoom, clamp into view, straighten any
  // rotation the pinch left behind.
  const settleZoom = () => {
    clampPan();
    rot = 0;
    img.style.transition = "transform 0.28s cubic-bezier(0.2,0.9,0.2,1)";
    img.style.transform = `translate3d(${tx}px, ${ty}px, 0) scale(${scale})`;
    backdrop.style.transition = "opacity 0.28s";
    backdrop.style.opacity = "1";
  };

  img.addEventListener("pointerdown", (e) => {
    img.setPointerCapture?.(e.pointerId);
    pointers.set(e.pointerId, { x: e.clientX, y: e.clientY });
    clearTimeout(tapTimer); // a new touch means this isn't a tap-and-wait dismiss
    if (raf) {
      cancelAnimationFrame(raf);
      raf = 0;
    }
    img.style.transition = "none";
    backdrop.style.transition = "none";
    ensureBase();
    if (pointers.size >= 2) {
      // Second finger down: start a pinch, anchoring the current midpoint + angle.
      const [a, b] = [...pointers.values()];
      pinchStartDist = Math.hypot(a.x - b.x, a.y - b.y) || 1;
      pinchStartScale = scale;
      pinchStartAngle = Math.atan2(b.y - a.y, b.x - a.x);
      pinchStartRot = rot;
      const midX = (a.x + b.x) / 2;
      const midY = (a.y + b.y) / 2;
      pinchVX = (midX - baseCX - tx) / scale;
      pinchVY = (midY - baseCY - ty) / scale;
      mode = "pinch";
      moved = true;
      pinched = true;
      suppressBackdropClick = true;
    } else {
      // First finger of a fresh gesture: pan if zoomed, else a candidate dismiss drag.
      pinched = false;
      sx = e.clientX;
      sy = e.clientY;
      panStartTx = tx;
      panStartTy = ty;
      lastX = e.clientX;
      lastY = e.clientY;
      lastT = e.timeStamp || performance.now();
      vx = vy = 0;
      moved = false;
      rot = 0;
      mode = scale > 1 ? "pan" : "drag";
    }
  });

  img.addEventListener("pointermove", (e) => {
    const p = pointers.get(e.pointerId);
    if (!p) return;
    p.x = e.clientX;
    p.y = e.clientY;
    if (mode === "pinch") {
      const pts = [...pointers.values()];
      if (pts.length < 2) return;
      const dist = Math.hypot(pts[0].x - pts[1].x, pts[0].y - pts[1].y) || 1;
      const midX = (pts[0].x + pts[1].x) / 2;
      const midY = (pts[0].y + pts[1].y) / 2;
      scale = Math.max(MIN_SCALE, Math.min(MAX_SCALE, (pinchStartScale * dist) / pinchStartDist));
      const ang = Math.atan2(pts[1].y - pts[0].y, pts[1].x - pts[0].x);
      rot = pinchStartRot + (ang - pinchStartAngle) * (180 / Math.PI); // free twist
      tx = midX - baseCX - scale * pinchVX;
      ty = midY - baseCY - scale * pinchVY;
      clampPan();
      schedule();
      return;
    }
    if (mode === "pan") {
      tx = panStartTx + (e.clientX - sx);
      ty = panStartTy + (e.clientY - sy);
      clampPan();
      schedule();
      return;
    }
    // mode === "drag": 1× dismiss drag with velocity sampling (px/ms).
    tx = e.clientX - sx;
    ty = e.clientY - sy;
    if (Math.abs(tx) > 6 || Math.abs(ty) > 6) moved = true;
    const now = e.timeStamp || performance.now();
    const dt = now - lastT;
    if (dt > 0) {
      vx = (e.clientX - lastX) / dt;
      vy = (e.clientY - lastY) / dt;
    }
    lastX = e.clientX;
    lastY = e.clientY;
    lastT = now;
    rot = tx / 40;
    schedule();
  });

  const armSuppress = () => {
    suppressBackdropClick = true;
    setTimeout(() => (suppressBackdropClick = false), 350);
  };

  const flingOrSettle = (e) => {
    // A tap on the photo. A second tap within the window is a double-tap (toggle
    // zoom); otherwise a lone tap dismisses at 1× — but only after the window
    // elapses, so it can't fire before a double-tap is ruled out.
    if (!moved) {
      const now = e.timeStamp || performance.now();
      if (now - lastTapT < TAP_MS && Math.hypot(e.clientX - lastTapX, e.clientY - lastTapY) < 30) {
        lastTapT = 0;
        zoomTo(scale > 1 ? MIN_SCALE : 2.5, e.clientX, e.clientY);
        armSuppress();
        return;
      }
      lastTapT = now;
      lastTapX = e.clientX;
      lastTapY = e.clientY;
      if (scale === 1) tapTimer = setTimeout(animateClose, TAP_MS); // lone tap → dismiss into place
      return;
    }
    // Anything that involved a pinch, or ended zoomed, settles — it never dismisses,
    // so pinching back down to 1× can't fling the photo away by accident.
    if (pinched || mode === "pan" || scale > 1) {
      if (scale <= 1.001) springBack();
      else settleZoom();
      armSuppress();
      return;
    }
    // Clean 1× drag: spring back, or fling off with momentum.
    const speed = Math.hypot(vx, vy); // px/ms
    if (speed < 0.55 && Math.hypot(tx, ty) < 130) {
      springBack();
      return;
    }
    // Fling: continue in the release direction (fall back to the drag direction if it
    // was a slow long drag), far enough to clear the screen, backdrop fading out.
    let dx = vx;
    let dy = vy;
    if (speed < 0.05) {
      dx = tx;
      dy = ty;
    }
    const norm = Math.hypot(dx, dy) || 1;
    const reach = Math.max(window.innerWidth, window.innerHeight) * 1.25;
    const fx = tx + (dx / norm) * reach;
    const fy = ty + (dy / norm) * reach;
    const spin = Math.max(-65, Math.min(65, fx / 20)); // tumbles more as it leaves
    closing = true;
    img.style.transition = "transform 0.5s cubic-bezier(0.25,0.8,0.35,1)";
    img.style.transform = `translate3d(${fx}px, ${fy}px, 0) rotate(${spin}deg)`;
    backdrop.style.transition = "opacity 0.45s";
    backdrop.style.opacity = "0";
    setTimeout(close, 480);
  };

  const onUp = (e) => {
    if (!pointers.has(e.pointerId)) return;
    pointers.delete(e.pointerId);
    img.releasePointerCapture?.(e.pointerId);
    if (raf) {
      cancelAnimationFrame(raf);
      raf = 0;
    }
    if (pointers.size === 1) {
      // Dropped from a pinch to one finger — hand off to pan/drag without a jump.
      const [rp] = [...pointers.values()];
      sx = rp.x;
      sy = rp.y;
      panStartTx = tx;
      panStartTy = ty;
      lastX = rp.x;
      lastY = rp.y;
      lastT = e.timeStamp || performance.now();
      vx = vy = 0;
      moved = true; // came from a pinch; not a tap
      mode = scale > 1 ? "pan" : "drag";
      return;
    }
    if (pointers.size >= 1) return;
    flingOrSettle(e);
  };
  img.addEventListener("pointerup", onUp);
  img.addEventListener("pointercancel", onUp);
}

// ---- websocket ----------------------------------------------------------

// Show (or hide, with "") the floating connection-status pill.
function showConnStatus(text) {
  const el = document.getElementById("conn-status");
  if (!el) return;
  el.textContent = text || "Reconnecting…";
  el.classList.toggle("hidden", !text);
}

// Append any messages the open feed is missing, without clearing it. Used both
// for the offline catch-up (resyncActive) and when re-showing a cached thread
// (live messages that arrived for a background thread aren't appended to its
// parked feed, so we reconcile on reopen). Incremental/append-only so it never
// flashes or fights the scroll position when there's nothing new.
async function catchUpActiveMessages() {
  const id = activeId;
  if (!id || !threadKeys[id]) return;
  // A chat-app thread catches up through the fold: re-fetch the window, fold
  // anything unseen (per-message-id dedupe makes the rest no-ops), re-render.
  // Without this, messages missed while the socket was down would only appear
  // after leaving and re-entering the thread.
  if (chatAppFor(id)) {
    try {
      const r = await (
        await fetch(`/api/messages?token=${encodeURIComponent(session.token)}&thread=${encodeURIComponent(id)}`)
      ).json();
      if (id !== activeId) return;
      for (const m of r.messages || []) await chatAppFoldMessage(id, m);
      renderActiveSurfaces();
    } catch (e) {
      console.error("catch up (lab)", e);
    }
    return;
  }
  try {
    const r = await (
      await fetch(`/api/messages?token=${encodeURIComponent(session.token)}&thread=${encodeURIComponent(id)}`)
    ).json();
    if (id !== activeId) return; // switched threads while fetching — abandon
    const feed = document.getElementById("feed");
    let added = 0;
    for (const m of r.messages || []) {
      if (msgEls[m.id]) continue; // already rendered (live or from the initial load)
      await appendMessage(id, m, false);
      added++;
    }
    // Jump to the newest when we appended something — and also when the user
    // was last at the bottom: a message that live-appended while rendering was
    // suspended (hidden tab, parked webview) never finished its smooth scroll,
    // leaving the feed shy of the newest with nothing left to append. Someone
    // reading history is never yanked down (feedAtBottom is false for them).
    if ((added || feedAtBottom) && id === activeId && feed) pinFeedToBottom(feed, openSeq);
  } catch (e) {
    console.error("catch up messages", e);
  }
}

// Catch up on messages missed while we were offline. The WebSocket only relays
// *live* messages — nothing is replayed on connect — so anything that arrived
// while the socket was down (phone asleep, tab hidden, a tapped notification
// re-focusing a now-stale tab) never reaches the open feed until you leave and
// re-enter the thread. Called on reconnect and on refocus: refresh the thread
// list (previews / last-activity / any new threads), then reconcile the open feed.
let resyncing = false;
async function resyncActive() {
  if (resyncing || !session) return;
  resyncing = true;
  try {
    await loadThreads();
    renderThreadList();
    await catchUpActiveMessages();
  } catch (e) {
    console.error("resync", e);
  } finally {
    resyncing = false;
  }
}

function connectWS() {
  const proto = location.protocol === "https:" ? "wss://" : "ws://";
  ws = new WebSocket(`${proto}${location.host}/ws?token=${encodeURIComponent(session.token)}`);
  ws.onopen = () => {
    // (Re)connected: hide the pill and (re)start the keepalive.
    if (reconnectStatusTimer) {
      clearTimeout(reconnectStatusTimer);
      reconnectStatusTimer = null;
    }
    showConnStatus("");
    wsConnected = true;
    updateSendVisibility(); // re-enable the send button now the socket's back
    setChatAppConnected(true); // and the mini-app composer's send button
    if (pingTimer) clearInterval(pingTimer);
    // Idle proxies drop WebSockets after ~60s; a tiny ping every 25s keeps it open.
    // The server ignores unknown frame types (see hub.go).
    pingTimer = setInterval(() => {
      if (ws && ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify({ type: "ping" }));
    }, 25000);
    // A reconnect (not the first connect) means we were offline — pull anything
    // the socket missed while it was down. The initial connect follows boot()'s
    // fresh load, so there's nothing to catch up on then.
    if (everConnected) resyncActive();
    everConnected = true;
  };
  ws.onmessage = async (ev) => {
    let msg;
    try {
      msg = JSON.parse(ev.data);
    } catch {
      return;
    }
    if (msg.type === "instance_key_nudge") {
      // A member lacks the instance key. If we hold it, (re-)wrap it to whoever's
      // missing it so they can decrypt names + photos (and publish their own).
      // Reload the roster first: the nudger is often a brand-new joiner who isn't
      // in our cached roster yet, so without this we'd skip the very person asking.
      if (instanceKeyB64) {
        try {
          await loadRoster();
          const ik = await (await fetch(`/api/instance-key?token=${encodeURIComponent(session.token)}`)).json();
          await grantInstanceKeyTo(ik.have || []);
          await refreshNamesUI(); // the reload may have added the new joiner to our roster
        } catch {}
      }
      return;
    }
    if (msg.type === "instance_key_granted") {
      // A holder just wrapped the instance key to us. Pick it up live (fetch +
      // unwrap) so an open tab recovers names + photos — and publishes our own
      // name — without waiting for a reload.
      if (!instanceKey) {
        await setupInstanceKey();
        await onInstanceKeyReady();
      }
      return;
    }
    if (msg.type === "label") {
      const e = roster.find((x) => x.user_id === msg.user_id);
      if (e) {
        e.label_blob = msg.label_blob;
        if (instanceKey) {
          try {
            e.label = await decrypt(instanceKey, msg.label_blob);
          } catch {}
        }
        await refreshNamesUI(); // a name changed — re-derive any thread titled by it
      }
      return;
    }
    if (msg.type === "avatar") {
      const e = roster.find((x) => x.user_id === msg.user_id);
      if (e) e.avatar = msg.blob_id;
      delete avatarURLs[msg.user_id];
      refreshAvatars();
      return;
    }
    if (msg.type === "thread_avatar") {
      const t = threads.find((x) => x.id === msg.thread_id);
      if (t) t.avatar = msg.blob_id;
      delete avatarURLs["t:" + msg.thread_id];
      refreshAvatars();
      return;
    }
    if (msg.type === "reaction") {
      // Chat app: reactions fold into the app's state (rev-bumped, so exactly
      // that bubble re-renders). The frame is server-computed — hostEvents keep
      // it unspoofable by wire payloads.
      if (chatAppFor(msg.thread_id)) {
        foldHostEvent(msg.thread_id, "chat", { type: "chat.react", msgId: msg.message_id, reactions: msg.reactions || [] });
        if (msg.thread_id === activeId) renderActiveSurfaces();
      }
      if (msg.thread_id === activeId && msgEls[msg.message_id]) {
        renderReactions(msgEls[msg.message_id], msg.message_id, msg.reactions || []);
      }
      return;
    }
    if (msg.type === "edit") {
      // Chat app: an edit (server-verified author) replaces the message text in
      // the fold; the original feed's in-place bubble update follows unchanged.
      if (chatAppFor(msg.thread_id) && threadKeys[msg.thread_id]) {
        try {
          const nd = await decrypt(threadKeys[msg.thread_id], msg.blob);
          foldHostEvent(msg.thread_id, "chat", { type: "chat.edit", msgId: msg.id, text: nd.text || "" });
          if (msg.thread_id === activeId) renderActiveSurfaces();
        } catch {}
      }
      if (msg.thread_id === activeId && msgEls[msg.id]) {
        try {
          const nd = await decrypt(threadKeys[msg.thread_id], msg.blob);
          // Re-validate after the await: a fast thread switch could have cleared
          // msgEls or changed the active thread while we were decrypting.
          if (msg.thread_id !== activeId || !msgEls[msg.id]) return;
          const bubble = msgEls[msg.id].querySelector(".bubble");
          if (bubble) {
            bubble.textContent = "";
            renderText(bubble, nd.text || "");
            markEdited(msgEls[msg.id]);
          }
          if (msgData[msg.id]) msgData[msg.id].data = nd;
        } catch {}
      }
      return;
    }
    if (msg.type === "delete") {
      // Chat app: a delete (server-verified author, ciphertext hard-deleted
      // upstream) removes the message from the fold.
      if (chatAppFor(msg.thread_id)) {
        foldHostEvent(msg.thread_id, "chat", { type: "chat.delete", msgId: msg.id });
        if (msg.thread_id === activeId) renderActiveSurfaces();
      }
      // Hard-deleted upstream: drop the bubble + its tracked state. (A separator
      // above it may briefly linger; harmless and gone on next thread open.)
      if (msg.thread_id === activeId && msgEls[msg.id]) {
        const next = nextMsgOf(msgEls[msg.id]);
        // Keep reply tallies honest: drop this message's tag, and if it was itself a
        // reply, decrement its parent's count.
        const parent = msgData[msg.id]?.data?.replyTo?.id;
        delete replyCountEls[msg.id];
        if (parent && replyCounts[parent]) {
          replyCounts[parent]--;
          paintReplyCount(parent);
        }
        msgEls[msg.id].remove();
        delete msgEls[msg.id];
        delete msgData[msg.id];
        if (next) {
          refreshSeparator(next);
          refreshSenderName(next);
        }
      }
      return;
    }
    if (msg.type === "typing") {
      onTyping(msg);
      return;
    }
    if (msg.type !== "msg") return;
    const tid = msg.thread_id;
    // A message in a DM we thought was pending means the invited person has joined
    // and started chatting — refresh roster + threads so their identity lands and the
    // "waiting to join" state clears (only they can post here until they've joined).
    const knownPending = threads.find((x) => x.id === tid);
    if (knownPending && pendingInvitee(knownPending)) {
      await loadRoster();
      await loadThreads();
    }
    if (!threadKeys[tid]) {
      // A thread we don't know yet (someone just added us / started a DM). In embed
      // mode the native sidebar owns the other threads and we have no private key to
      // unwrap them, so ignore anything but the active thread.
      if (embed) return;
      // The sender may be someone we haven't seen either (a new joiner's first DM,
      // a bot like Eleven welcoming us) — without a roster refresh they render as
      // "Someone" until the next full reload.
      await loadRoster();
      await loadThreads();
      renderThreadList();
      return;
    }
    // Relay-only presence traffic (typing, live cursors): decrypt and hand to
    // the owning app's ephemeral hook. Never stored (the frame has no id),
    // never folded, no unread/preview side-effects.
    if (msg.ephemeral) {
      try {
        const p = await decrypt(threadKeys[tid], msg.blob);
        if (isAppType(p.type)) deliverEphemeral(tid, p);
      } catch {}
      return;
    }
    // New activity reopens a closed chat (the server clears its hidden flag too).
    hidden[tid] = false;
    // Decrypt once up front: the payload feeds the list preview, and the sender
    // identity inside it decides the unread dot — your own message (sent from
    // another device or tab) must not light the chat up, and replying elsewhere
    // means you've read it, so it clears an existing dot too.
    let payload = null;
    try {
      payload = await decrypt(threadKeys[tid], msg.blob);
    } catch {}
    // A mini-app event, not a chat message: fold it (so the app's state stays
    // current), then let the OWNING APP decide its presence — its notify hook
    // may toast/alert (a live event, possibly a scheduled one the server just
    // delivered, no matter which thread is open; history refolds never do),
    // its preview hook may retitle the sidebar line, and its unread hook may
    // light the dot. Apps that opt out of all three stay silent, the old
    // hardcoded behaviour.
    if (payload && isAppType(payload.type)) {
      const owner = threadApp[tid];
      if (owner) {
        // An app-thread's own event: fold into its app (App view) AND as a bot
        // bubble (Chat view), then re-render whichever view is open. This is the
        // "reminder arrives as a DM" path — the bubble is the alert (no toast).
        foldEvent(tid, payload, { id: msg.id, ts: payload.ts });
        foldAppEventBubble(tid, owner, payload, { id: msg.id, ts: payload.ts });
        if (tid === activeId) renderActiveSurfaces();
      } else if (tid === activeId) {
        await appendMessage(tid, msg, true);
      } else {
        foldEvent(tid, payload, { id: msg.id, ts: payload.ts });
      }
      notifyLive(tid, payload);
      const pv = appPreview(payload);
      if (pv) threadPreview[tid] = pv;
      if (tid !== activeId && appUnread(payload) && !ownMessage(payload, myUserId, session.name)) {
        unread[tid] = true;
      }
      const at = threads.find((x) => x.id === tid);
      if (at) at.last_at = msg.created_at || Math.floor(Date.now() / 1000);
      renderThreadList();
      return;
    }
    // Chat app: a plain message (no type; text and/or attachments) folds into the
    // chat app so the feed stays live alongside original clients. Also for an
    // app-thread's chat view — it's a regular DM, so notes you type there just work
    // (folded + rendered), whether or not its bot ever replies.
    if ((chatAppFor(tid) || threadApp[tid]) && payload && !payload.type && (payload.text || payload.attachments)) {
      foldHostEvent(tid, "chat", { ...payload, type: "chat.msg" }, { id: msg.id, ts: payload.ts });
      if (tid === activeId) renderActiveSurfaces();
    }
    if (tid === activeId) {
      // A chat-app thread already drew this message via renderActiveSurfaces()
      // above; the classic-feed appendMessage would only re-decrypt the same blob
      // and paint a phantom bubble into the hidden #feed, so skip it there. Original
      // clients (chatAppFor null, incl. useOriginalChat) still get the real append.
      if (!chatAppFor(tid)) await appendMessage(tid, msg, true);
    } else {
      unread[tid] = !ownMessage(payload, myUserId, session.name);
      bumpThread(tid);
    }
    // Refresh the chat-list preview + last-activity time for this thread.
    const t = threads.find((x) => x.id === tid);
    if (t) {
      t.last_at = msg.created_at || Math.floor(Date.now() / 1000);
      if (payload) {
        const preview = previewText(t, payload);
        threadPreview[tid] = preview;
        maybeNativeNotify(tid, payload, preview);
      }
    }
    renderThreadList();
    // If the just-joined invitee's message cleared the pending state, drop the
    // waiting card and reveal the normal feed/composer.
    if (tid === activeId) updatePendingBanner(threads.find((x) => x.id === tid));
  };
  ws.onclose = () => {
    wsConnected = false;
    updateSendVisibility(); // grey out send — a message now would be dropped
    setChatAppConnected(false); // and grey the mini-app composer's send button too
    if (pingTimer) {
      clearInterval(pingTimer);
      pingTimer = null;
    }
    // Only flash "Reconnecting…" if the outage persists past a brief blip.
    if (!reconnectStatusTimer) {
      reconnectStatusTimer = setTimeout(() => showConnStatus("Reconnecting…"), 2500);
    }
    setTimeout(connectWS, 2000);
  };
  ws.onerror = () => {
    try {
      ws.close();
    } catch {}
  };
}

function bumpThread(id) {
  const i = threads.findIndex((t) => t.id === id);
  if (i > 0) {
    const [t] = threads.splice(i, 1);
    threads.unshift(t);
  }
}

// ---- typing indicators (thread-scoped, ephemeral) -----------------------
// The name + expiry ride encrypted inside the blob; the server is a blind relay
// (see hub.go's "typing" case) and fans it only to the thread's other members.

// Paint the typing indicator from the live set. It lives INSIDE the feed as
// its last row (appended below the newest message) rather than in a band between
// feed and composer: a band resized the feed as it toggled — jolting the stream —
// and the native shells (iOS/macOS) float their composer over the page bottom,
// which covered it entirely. In-stream it scrolls with the messages.
//
// DMs get an iMessage-style incoming bubble with pulsing dots — the typer can
// only be the one other person, so a name adds nothing. Groups keep the named
// "X is typing…" line, where knowing who matters.
function renderTyping() {
  const names = [...typingUntil.keys()];
  if (names.length === 0) {
    if (typingEl) typingEl.remove();
    return;
  }
  const feed = document.getElementById("feed");
  if (!feed) return;
  if (!typingEl) {
    typingEl = document.createElement("div");
    typingEl.setAttribute("aria-live", "polite");
  }
  const dm = (threads.find((x) => x.id === activeId) || {}).kind === "dm";
  const label = typingSummary(names);
  // Only rebuild the contents on a real change — recreating the dots on every
  // ~10s beat would visibly restart their animation.
  if (typingEl.dataset.mode !== (dm ? "bubble" : "text") || typingEl.dataset.label !== label) {
    typingEl.dataset.mode = dm ? "bubble" : "text";
    typingEl.dataset.label = label;
    typingEl.className = dm ? "typing typing-bubble" : "typing";
    typingEl.textContent = ""; // textContent: names are untrusted
    if (dm) {
      for (let i = 0; i < 3; i++) {
        const dot = document.createElement("span");
        dot.className = "dot";
        typingEl.appendChild(dot);
      }
      const sr = document.createElement("span"); // dots say nothing to a screen reader
      sr.className = "sr-only";
      sr.textContent = label;
      typingEl.appendChild(sr);
    } else {
      typingEl.textContent = label;
    }
  }
  const wasAtBottom = feed.scrollHeight - feed.scrollTop - feed.clientHeight < 80;
  feed.appendChild(typingEl); // (re-)appending keeps it below the newest message
  if (wasAtBottom) feed.scrollTop = feed.scrollHeight;
}

// Prune lapsed typers once a second, but only while someone's typing — the timer
// stops itself when the set empties, so a quiet chat runs no idle interval.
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

// A received typing beat: ignore other threads, decrypt to learn who, drop our
// own echo, and (re)set that sender's expiry to now + their requested duration.
async function onTyping(msg) {
  if (msg.thread_id !== activeId) return; // only show typing for the open thread
  const key = threadKeys[msg.thread_id];
  if (!key) return;
  let payload;
  try {
    payload = await decrypt(key, msg.blob);
  } catch {
    return; // wrong key or corrupt — ignore
  }
  if (!payload || !payload.name || payload.name === session.name) return;
  const secs = Math.min(Math.max(Number(payload.expiry) || 0, 0), 60); // clamp; bad input → 0
  if (secs <= 0) {
    // expiry 0 = an explicit "stopped typing" beat — clear this sender now.
    if (typingUntil.delete(payload.name)) renderTyping();
    return;
  }
  typingUntil.set(payload.name, Date.now() + secs * 1000);
  renderTyping();
  ensureTypingSweep();
}

// Broadcast one typing beat for the open thread, encrypted with its key. expiry 0
// is a "stopped typing" signal that clears the indicator on receivers immediately.
async function sendTyping(expiry = TYPING_EXPIRY_S) {
  if (!ws || ws.readyState !== WebSocket.OPEN || !activeId) return;
  const key = threadKeys[activeId];
  if (!key) return;
  const blob = await encrypt(key, {
    type: MESSAGE_TYPE_TYPING,
    name: session.name,
    expiry,
  });
  ws.send(JSON.stringify({ type: "typing", thread_id: activeId, blob }));
}

function stopTyping() {
  const wasTyping = !!(typingBeat || typingIdle);
  if (typingBeat) clearInterval(typingBeat);
  if (typingIdle) clearTimeout(typingIdle);
  typingBeat = null;
  typingIdle = null;
  // If we'd been typing, tell receivers we've stopped so they clear the indicator
  // now instead of waiting out the ~15s beat expiry.
  if (wasTyping) sendTyping(0);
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

// Clear the receiver-side state + UI (e.g. when switching threads).
function resetTyping() {
  typingUntil.clear();
  if (typingSweep) {
    clearInterval(typingSweep);
    typingSweep = null;
  }
  renderTyping();
}

// ---- group actions (thread kebab) ---------------------------------------

// Edit group: photo + name in one modal (mirrors editProfile). The group photo
// rides on the thread key (member-readable, server-blind), like its messages.
// The explicit name stored for a group (decrypted from name_blob), or "" when
// none is set — distinct from the display title, which falls back to the member
// names. The edit field shows THIS, so a nameless group reads as blank (and
// keeps auto-generating) rather than looking like its members are its name.
async function storedGroupName(t) {
  if (t && t.kind === "group" && t.name_blob && threadKeys[t.id]) {
    try {
      return (await decrypt(threadKeys[t.id], t.name_blob)).name || "";
    } catch {
      return "";
    }
  }
  return "";
}

async function editGroup() {
  const t = threads.find((x) => x.id === activeId);
  if (!t || t.kind !== "group") return;
  const id = activeId;
  // The auto-title (member names) — shown as the field's placeholder, and the
  // display name to fall back to if the explicit name is cleared.
  const autoName = autoGroupTitle((t.members || []).filter((x) => x !== myUserId).map(rosterLabel));
  const stored = await storedGroupName(t);
  const backdrop = modal();
  const card = backdrop.querySelector(".sheet");
  const h = document.createElement("h2");
  h.textContent = "Edit group";
  card.appendChild(h);

  const loader = () => threadAvatarFor(id);
  const av = avatarEl(threadName[id] || "?", loader);
  av.classList.add("avatar-lg");
  const photoBtn = document.createElement("button");
  photoBtn.className = "linkish";
  photoBtn.type = "button";
  photoBtn.textContent = "Change photo";
  const photoInput = document.createElement("input");
  photoInput.type = "file";
  photoInput.accept = "image/*";
  photoInput.style.display = "none";
  photoBtn.onclick = () => photoInput.click();
  photoInput.onchange = async () => {
    const f = photoInput.files[0];
    photoInput.value = "";
    if (!f) return;
    photoBtn.disabled = true;
    photoBtn.textContent = "Uploading…";
    try {
      const { bytes } = await processImage(f, 400);
      if (bytes.length > MAX_UPLOAD) throw new Error("too big");
      const enc = await encryptBytes(threadKeys[id], bytes);
      const up = await fetch(`/api/upload?token=${encodeURIComponent(session.token)}`, { method: "POST", body: enc });
      if (!up.ok) throw new Error("upload");
      const { id: blobId } = await up.json();
      const r = await fetch(`/api/threads/${encodeURIComponent(id)}/avatar`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: session.token, blob_id: blobId }),
      });
      if (!r.ok) throw new Error("server");
      t.avatar = blobId;
      delete avatarURLs["t:" + id];
      paintAvatar(av, threadName[id] || "?", loader);
      if (activeId === id) paintHeaderAvatar(id);
      renderThreadList();
      photoBtn.textContent = "Change photo";
    } catch (e) {
      console.error(e);
      photoBtn.textContent = "Couldn't upload — try again";
    } finally {
      photoBtn.disabled = false;
    }
  };
  const avWrap = document.createElement("div");
  avWrap.style.cssText = "text-align:center;margin:6px 0 12px";
  avWrap.appendChild(av);
  avWrap.appendChild(document.createElement("br"));
  avWrap.appendChild(photoBtn);
  avWrap.appendChild(photoInput);
  card.appendChild(avWrap);

  const label = document.createElement("label");
  label.className = "field-label";
  label.textContent = "Group name";
  const input = document.createElement("input");
  input.value = stored; // the explicit name, blank if none — not the auto-title
  input.placeholder = autoName; // ghost text previews the auto-generated name
  input.maxLength = 60;
  // A blank field still shows the auto-name's initial on the avatar.
  input.addEventListener("input", () => paintAvatar(av, input.value || autoName || "?", loader));
  card.appendChild(label);
  card.appendChild(input);

  const foot = document.createElement("div");
  foot.className = "sheet-foot";
  const cancel = document.createElement("button");
  cancel.className = "secondary";
  cancel.textContent = "Cancel";
  cancel.onclick = () => backdrop.remove();
  const save = document.createElement("button");
  save.textContent = "Save";
  save.onclick = async () => {
    const next = input.value.trim();
    if (next !== stored) {
      save.disabled = true;
      try {
        // A blank name clears it (name_blob=""), so the group reverts to its
        // auto-generated member-name title.
        const name_blob = next ? await encrypt(threadKeys[id], { name: next }) : "";
        const r = await fetch(`/api/threads/${encodeURIComponent(id)}/name`, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ token: session.token, name_blob }),
        });
        if (!r.ok) throw new Error("server");
        t.name_blob = name_blob;
        threadName[id] = next || autoName;
        if (activeId === id) document.getElementById("thread-title").textContent = threadName[id];
        renderThreadList();
      } catch {
        save.disabled = false;
        save.textContent = "Couldn't save — try again";
        return;
      }
    }
    backdrop.remove();
  };
  foot.appendChild(cancel);
  foot.appendChild(save);
  card.appendChild(foot);
  input.focus();
}

function showMembers() {
  const t = threads.find((x) => x.id === activeId);
  if (!t) return;
  const backdrop = modal();
  const card = backdrop.querySelector(".sheet");
  const h = document.createElement("h2");
  h.textContent = "Members";
  card.appendChild(h);
  const isGroup = t.kind === "group";
  const list = document.createElement("div");
  list.className = "pick-list";
  for (const uid of t.members || []) {
    const name = rosterLabel(uid);
    const me = uid === myUserId;
    const row = document.createElement("div");
    row.className = "list-row" + (me ? " static" : "");

    // The identity area (avatar + name); tapping a member opens/reopens a DM.
    const main = document.createElement(me ? "div" : "button");
    main.className = "member-main";
    main.appendChild(avatarEl(name, () => avatarFor(uid)));
    const lbl = document.createElement("span");
    lbl.style.display = "flex"; // center the name with its badge
    lbl.style.alignItems = "center";
    const lblText = document.createElement("span");
    lblText.style.minWidth = "0"; // keep ellipsis truncation inside the flex line
    lblText.textContent = me ? `${name} (you)` : name;
    lbl.appendChild(lblText);
    // Transparency: a bot in the room stays visibly a bot, not just in the picker.
    const entry = roster.find((x) => x.user_id === uid);
    if (entry && entry.is_agent) lbl.appendChild(agentTag(false, entry.kind));
    main.appendChild(lbl);
    if (!me)
      main.onclick = async () => {
        backdrop.remove();
        const dm = existingDM(uid);
        if (dm) {
          openThread(dm.id); // already have a DM — reopen it, don't start a second
          return;
        }
        try {
          const id = await createThread([uid], { group: false });
          await loadThreads();
          renderThreadList();
          openThread(id);
        } catch (e) {
          console.error(e);
        }
      };
    row.appendChild(main);

    // Remove-from-group (groups only, not yourself — use Leave for that).
    if (!me && isGroup) {
      const rm = document.createElement("button");
      rm.className = "member-remove";
      rm.textContent = "Remove";
      rm.setAttribute("aria-label", `Remove ${name}`);
      rm.onclick = () => removeMember(uid, name, backdrop);
      row.appendChild(rm);
    }
    list.appendChild(row);
  }
  card.appendChild(list);
}

// Remove another member from the current group (any member may; no key rotation —
// the server just stops delivering to them, like leaving). Confirms first.
async function removeMember(uid, name, backdrop) {
  const id = activeId;
  const t = threads.find((x) => x.id === id);
  if (!t || t.kind !== "group") return;
  if (!confirm(`Remove ${name} from the group?`)) return;
  try {
    const r = await fetch(`/api/threads/${encodeURIComponent(id)}/remove`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token, user_id: uid }),
    });
    if (!r.ok) throw new Error("server");
  } catch {
    alert("Couldn't remove them. Try again.");
    return;
  }
  if (backdrop) backdrop.remove();
  await loadThreads(); // refresh members + the (possibly member-derived) name
  renderThreadList();
  if (activeId === id) paintThreadHeader(id); // update the member count / title
}

// Close (hide) the open chat: it drops off the list until there's new activity or
// you find it via search. Per-user, synced across your devices.
async function closeChat() {
  const id = activeId;
  if (!id) return;
  hidden[id] = true;
  fetch(`/api/threads/${encodeURIComponent(id)}/hidden`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ token: session.token, hidden: true }),
  }).catch(() => {});
  stashFeed(id); // keep its rendered feed cached for a quick reopen
  activeId = null;
  localStorage.removeItem(ACTIVE_KEY); // don't reopen a closed chat on refresh
  renderThreadList();
  document.getElementById("thread-view").classList.add("hidden");
  document.getElementById("thread-empty").classList.remove("hidden");
  showList();
}

// Pin/unpin the open chat: pinned chats float to the top of the list. Per-user,
// synced across your devices.
function togglePin() {
  const id = activeId;
  if (!id) return;
  pinned[id] = !pinned[id];
  fetch(`/api/threads/${encodeURIComponent(id)}/pinned`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ token: session.token, pinned: pinned[id] }),
  }).catch(() => {});
  document.getElementById("thread-pin").textContent = pinned[id] ? "Unpin chat" : "Pin chat";
  renderThreadList();
}

// addPeople adds joined instance members (not already in the group) by wrapping
// the group key to each of their roster public keys.
function addPeople() {
  const t = threads.find((x) => x.id === activeId);
  if (!t || t.kind !== "group") return;
  const here = new Set(t.members || []);
  // Joined connections only (keyless = pending invitee, no pubkey to wrap to).
  const candidates = roster.filter((e) => !here.has(e.user_id) && e.public_key);
  const backdrop = modal();
  const card = backdrop.querySelector(".sheet");
  const h = document.createElement("h2");
  h.textContent = "Add people";
  card.appendChild(h);
  if (!candidates.length) {
    const p = document.createElement("p");
    p.className = "sub";
    p.textContent = "Everyone who's joined is already in this group.";
    card.appendChild(p);
    return;
  }

  const filter = document.createElement("input");
  filter.placeholder = "Search people";
  filter.className = "sheet-input";
  card.appendChild(filter);
  const list = document.createElement("div");
  list.className = "pick-list";
  card.appendChild(list);

  const selected = new Set();
  const add = document.createElement("button");
  const renderList = () => {
    const q = filter.value.trim().toLowerCase();
    list.innerHTML = "";
    const matches = candidates.filter((x) => x.label.toLowerCase().includes(q));
    const addRow = (e) => {
      const row = document.createElement("label");
      row.className = "list-row";
      const cb = document.createElement("input");
      cb.type = "checkbox";
      cb.checked = selected.has(e.user_id);
      cb.onchange = () => {
        cb.checked ? selected.add(e.user_id) : selected.delete(e.user_id);
        add.disabled = selected.size === 0;
      };
      row.appendChild(cb);
      row.appendChild(pickerName(e));
      list.appendChild(row);
    };
    // Same People/Helpers split as the new-chat picker: adding a bot to a group
    // is a distinct, visible act — never something buried among the people.
    const people = matches.filter((e) => !e.is_agent);
    const helpers = matches.filter((e) => e.is_agent);
    if (people.length && helpers.length) list.appendChild(pickerSection("People"));
    for (const e of people) addRow(e);
    if (helpers.length) list.appendChild(pickerSection("Helpers"));
    for (const e of helpers) addRow(e);
  };
  filter.addEventListener("input", renderList);
  renderList();

  const foot = document.createElement("div");
  foot.className = "sheet-foot";
  const cancel = document.createElement("button");
  cancel.className = "secondary";
  cancel.textContent = "Cancel";
  cancel.onclick = () => backdrop.remove();
  add.textContent = "Add";
  add.disabled = true;
  add.onclick = async () => {
    add.disabled = true;
    try {
      const b64 = threadKeyB64[activeId];
      for (const uid of selected) {
        const e = roster.find((x) => x.user_id === uid);
        const wrapped = await wrapThreadKey(b64, e.public_key);
        const r = await fetch(`/api/threads/${encodeURIComponent(activeId)}/members`, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ token: session.token, user_id: uid, wrapped }),
        });
        if (!r.ok) throw new Error("server");
      }
      backdrop.remove();
      await loadThreads();
      renderThreadList();
      if (activeId) paintThreadHeader(activeId); // refresh the member count / name
    } catch (e) {
      console.error(e);
      add.disabled = false;
      add.textContent = "Couldn't add — try again";
    }
  };
  foot.appendChild(cancel);
  foot.appendChild(add);
  card.appendChild(foot);
}

// Set a group photo: downscaled, encrypted with the THREAD key (so only members
// can see it), uploaded, and pointed at via the thread's avatar_blob.
async function leaveGroup() {
  const t = threads.find((x) => x.id === activeId);
  if (!t || t.kind !== "group") return;
  if (!confirm(`Leave "${threadName[activeId] || "this group"}"? You won't get new messages.`)) return;
  try {
    const r = await fetch(`/api/threads/${encodeURIComponent(activeId)}/leave`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token }),
    });
    if (!r.ok) throw new Error("server");
  } catch {
    return alert("Couldn't leave the group. Try again.");
  }
  threads = threads.filter((x) => x.id !== activeId);
  delete threadKeys[activeId];
  activeId = null;
  localStorage.removeItem(ACTIVE_KEY); // the thread we were in is gone
  renderThreadList();
  document.getElementById("thread-view").classList.add("hidden");
  document.getElementById("thread-empty").classList.remove("hidden");
  showList();
}

// ---- new chat (roster picker) -------------------------------------------

// The existing DM thread with a person, if any. There's exactly one DM per pair
// (the server enforces it too), so starting a chat with someone you already DM
// should just reopen it — never spawn a second.
function existingDM(userId) {
  return threads.find((t) => t.kind === "dm" && (t.members || []).includes(userId));
}

// Press Enter in a sheet field to fire its primary action (create / open the top
// match). Ignores Shift+Enter and IME composition.
function submitOnEnter(input, action) {
  input.addEventListener("keydown", (e) => {
    if (e.key === "Enter" && !e.shiftKey && !e.isComposing) {
      e.preventDefault();
      action();
    }
  });
}

function showNewChat() {
  // Only joined connections can be picked for a new DM/group. Keyless entries are
  // pending invitees who haven't joined yet — they already have their own chat.
  const others = roster.filter((e) => e.user_id !== myUserId && e.public_key);
  const backdrop = modal();
  const card = backdrop.querySelector(".sheet");

  // Run a createThread promise, then close the sheet and open the new thread.
  const go = async (promise, btn) => {
    btn.disabled = true;
    try {
      const id = await promise;
      backdrop.remove();
      await loadThreads();
      renderThreadList();
      openThread(id);
    } catch (e) {
      console.error(e);
      btn.disabled = false;
      btn.textContent = "Couldn't start — try again";
    }
  };

  // Apps (To-do, Reminders, …) share the ONE scrollable list with people and
  // helpers, as their own "Apps" group. They aren't roster members you DM,
  // though: tapping one opens (or reopens) its personal app-thread via
  // resolveAppThread, never createThread. matchingApps filters the registry's
  // scope:"personal" set by the same query as the people search.
  const matchingApps = (q) =>
    personalApps().filter((a) => (a.title || a.name).toLowerCase().includes(q));
  const addAppRow = (listEl, app) => {
    const b = document.createElement("button");
    b.className = "list-row";
    const g = document.createElement("span");
    g.className = "avatar app-avatar";
    g.textContent = app.glyph || "▦";
    const nm = document.createElement("span");
    nm.textContent = app.title || app.name;
    b.append(g, nm);
    b.onclick = async () => {
      backdrop.remove();
      const id = await resolveAppThread(app.name);
      if (id) openThread(id);
    };
    listEl.appendChild(b);
  };

  // "people": tap a name → DM. "group": multi-select + name → group.
  const render = (mode) => {
    card.innerHTML = "";
    const head = document.createElement("div");
    head.className = "sheet-head";
    const h = document.createElement("h2");
    h.textContent = mode === "group" ? "New group" : mode === "invite" ? "Invite someone" : "New chat";
    head.appendChild(h);
    // Secondary actions for the default "people" view: switch to a group, and — when
    // the admin allows it — invite someone new to the server.
    if (mode === "people") {
      if (others.length) {
        const toggle = document.createElement("button");
        toggle.className = "linkish";
        toggle.textContent = "New group";
        toggle.onclick = () => render("group");
        head.appendChild(toggle);
      }
      if (USER_INVITES) {
        const inv = document.createElement("button");
        inv.className = "linkish";
        inv.textContent = "Invite someone";
        inv.onclick = () => render("invite");
        head.appendChild(inv);
      }
    }
    card.appendChild(head);

    // Invite a brand-new person: name them, mint a link, open the pending DM.
    if (mode === "invite") {
      const note = document.createElement("p");
      note.className = "sub";
      note.style.padding = "0 4px 6px";
      note.textContent =
        "They'll get a private chat with you and a link to join. Anyone with the link can read that chat, so share it directly with them.";
      card.appendChild(note);
      const who = document.createElement("input");
      who.placeholder = "Their name (e.g. Grandma)";
      who.maxLength = 60;
      who.className = "sheet-input";
      card.appendChild(who);
      const foot = document.createElement("div");
      foot.className = "sheet-foot";
      const cancel = document.createElement("button");
      cancel.className = "secondary";
      cancel.textContent = "Cancel";
      cancel.onclick = () => render("people");
      const create = document.createElement("button");
      create.textContent = "Create invite";
      create.disabled = true;
      who.addEventListener("input", () => (create.disabled = !who.value.trim()));
      create.onclick = () => go(inviteSomeone(who.value.trim()), create);
      submitOnEnter(who, () => create.click());
      foot.appendChild(cancel);
      foot.appendChild(create);
      card.appendChild(foot);
      who.focus();
      return;
    }

    if (!others.length) {
      const p = document.createElement("p");
      p.className = "sub";
      if (USER_INVITES) {
        p.textContent = "No connections yet — invite someone to start chatting.";
        card.appendChild(p);
        const btn = document.createElement("button");
        btn.textContent = "Invite someone";
        btn.onclick = () => render("invite");
        card.appendChild(btn);
      } else {
        p.textContent = "No one else to chat with yet. Ask the admin to invite people.";
        card.appendChild(p);
      }
      const apps = matchingApps("");
      if (apps.length) {
        const list = document.createElement("div");
        list.className = "pick-list";
        list.appendChild(pickerSection("Apps"));
        for (const app of apps) addAppRow(list, app);
        card.appendChild(list);
      }
      return;
    }

    let nameInput;
    if (mode === "group") {
      nameInput = document.createElement("input");
      nameInput.placeholder = "Group name (optional)";
      nameInput.maxLength = 60;
      nameInput.className = "sheet-input";
      card.appendChild(nameInput);
    }

    const filter = document.createElement("input");
    filter.placeholder = "Search";
    filter.className = "sheet-input";
    card.appendChild(filter);

    const list = document.createElement("div");
    list.className = "pick-list";
    card.appendChild(list);

    const selected = new Set();
    const create = document.createElement("button");

    const renderList = () => {
      const q = filter.value.trim().toLowerCase();
      list.innerHTML = "";
      const addRow = (e) => {
        if (mode === "group") {
          const row = document.createElement("label");
          row.className = "list-row";
          const cb = document.createElement("input");
          cb.type = "checkbox";
          cb.checked = selected.has(e.user_id);
          cb.onchange = () => {
            cb.checked ? selected.add(e.user_id) : selected.delete(e.user_id);
            create.disabled = selected.size === 0;
          };
          row.appendChild(cb);
          row.appendChild(pickerName(e));
          list.appendChild(row);
        } else {
          const b = document.createElement("button");
          b.className = "list-row";
          b.appendChild(pickerName(e));
          b.onclick = () => {
            const dm = existingDM(e.user_id);
            if (dm) {
              backdrop.remove();
              openThread(dm.id); // already chatting — just reopen it
              return;
            }
            go(createThread([e.user_id], { group: false }), b);
          };
          list.appendChild(b);
        }
      };
      // Three groups in the one scrollable list: people, then bots/AI under
      // "Helpers", then personal apps under "Apps" (people picker only — a group's
      // member list can't include an app). People get a heading only when another
      // group sits alongside them (a lone people list needs no label); helpers and
      // apps always get theirs, since each is deliberately "not a person".
      const people = others.filter((e) => !e.is_agent && e.label.toLowerCase().includes(q));
      const helpers = others.filter((e) => e.is_agent && e.label.toLowerCase().includes(q));
      const apps = mode === "people" ? matchingApps(q) : [];
      if (!people.length && !helpers.length && !apps.length) {
        const p = document.createElement("p");
        p.className = "sub";
        p.style.padding = "12px 28px";
        p.textContent = "No matches.";
        list.appendChild(p);
        return;
      }
      if (people.length && (helpers.length || apps.length)) list.appendChild(pickerSection("People"));
      for (const e of people) addRow(e);
      if (helpers.length) list.appendChild(pickerSection("Helpers"));
      for (const e of helpers) addRow(e);
      if (apps.length) list.appendChild(pickerSection("Apps"));
      for (const app of apps) addAppRow(list, app);
    };
    filter.addEventListener("input", renderList);
    renderList();

    // Enter submits: in a group, create it; in the picker, open the top match.
    submitOnEnter(filter, () => {
      if (mode === "group") return create.click();
      const first = list.querySelector("button.list-row");
      if (first) first.click();
    });
    if (mode === "group") submitOnEnter(nameInput, () => create.click());

    if (mode === "group") {
      const foot = document.createElement("div");
      foot.className = "sheet-foot";
      const cancel = document.createElement("button");
      cancel.className = "secondary";
      cancel.textContent = "Cancel";
      cancel.onclick = () => render("people");
      create.textContent = "Create group";
      create.disabled = true;
      create.onclick = () =>
        go(createThread([...selected], { group: true, name: nameInput.value.trim() }), create);
      foot.appendChild(cancel);
      foot.appendChild(create);
      card.appendChild(foot);
    }
  };
  render("people");
}

// createThread generates a fresh key, wraps it to every member (me + picked),
// and posts the thread (DM, or group with an encrypted name). Returns the id.
async function createThread(otherIds, opts = {}) {
  const group = !!opts.group;
  const { key, b64 } = await generateKey();
  const memberIds = [myUserId, ...otherIds];
  const members = [];
  for (const uid of memberIds) {
    const e = roster.find((x) => x.user_id === uid);
    members.push({ user_id: uid, wrapped: await wrapThreadKey(b64, e.public_key) });
  }
  const body = { token: session.token, kind: group ? "group" : "dm", members };
  // Only store a name when one was actually given — a nameless group falls back
  // to its member names for display (see displayName), rather than "Group".
  if (group && opts.name) body.name_blob = await encrypt(key, { name: opts.name });
  const r = await (
    await fetch("/api/threads", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body),
    })
  ).json();
  if (!r.thread_id) throw new Error("no thread id");
  // The server dedupes DMs: if one already exists it returns it with existing:true.
  // Keep that thread's real key — don't overwrite it with the throwaway key we
  // generated for the would-be new thread (which no member could decrypt).
  if (!r.existing) {
    threadKeys[r.thread_id] = key;
    threadKeyB64[r.thread_id] = b64;
  }
  return r.thread_id;
}

// ---- inviting a new person straight into a DM ---------------------------

// inviteSomeone creates a pending DM with a brand-new person plus a link they use
// to join. The browser generates the DM key, wraps it to us (so we hold it) and
// encrypts it to the invite secret (so the joiner recovers it) — the server only
// stores blobs. Returns the pending thread id; the link lands in inviteLinks.
async function inviteSomeone(name) {
  const T = randomSecret();
  const { id, wrapKey, claimHash } = await deriveInvite(T);
  const { key, b64 } = await generateKey();
  const me = roster.find((e) => e.user_id === myUserId);
  if (!me || !me.public_key) throw new Error("your account isn't loaded yet");
  if (!instanceKey) throw new Error("still setting up — try again in a moment");
  const selfWrapped = await wrapThreadKey(b64, me.public_key);
  const wrapped = await encrypt(wrapKey, { threadKey: b64 });
  // The invitee's name is stored encrypted under the instance key (the server never
  // sees it); the plaintext name rides in the invite link's #fragment for pre-fill.
  const labelBlob = await encrypt(instanceKey, name);
  const r = await (
    await fetch("/api/invites", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token, label_blob: labelBlob, id, wrapped, self_wrapped: selfWrapped, claim_hash: claimHash }),
    })
  ).json();
  if (!r.thread_id) throw new Error("invite failed");
  threadKeys[r.thread_id] = key;
  threadKeyB64[r.thread_id] = b64;
  inviteLinks[r.thread_id] = inviteLink(name, T);
  // Add the (keyless) invitee to our local roster now, so the pending DM titles by
  // their name straight away — without waiting for the next connections reload.
  if (r.user_id && !roster.some((e) => e.user_id === r.user_id)) {
    roster.push({ user_id: r.user_id, label: name, label_blob: labelBlob, public_key: "", avatar: "" });
  }
  return r.thread_id;
}

// resendInvite mints a fresh link for a pending invitee whose earlier link was lost
// (the secret is never recoverable from the server). Re-encrypts the DM key we
// still hold to a new secret, tied to the same pending chat. Returns the new link.
async function resendInvite(threadId) {
  const b64 = threadKeyB64[threadId];
  if (!b64) throw new Error("no key");
  const t = threads.find((x) => x.id === threadId);
  const other = (t.members || []).find((uid) => uid !== myUserId);
  const name = rosterLabel(other);
  const T = randomSecret();
  const { id, wrapKey, claimHash } = await deriveInvite(T);
  const wrapped = await encrypt(wrapKey, { threadKey: b64 });
  const r = await (
    await fetch("/api/invites", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token, id, wrapped, thread_id: threadId, claim_hash: claimHash }),
    })
  ).json();
  if (!r.ok) throw new Error("resend failed");
  inviteLinks[threadId] = inviteLink(name, T);
  return inviteLinks[threadId];
}

// cancelInvitedChat tears down a pending DM whose invitee never joined.
async function cancelInvitedChat(threadId) {
  if (!confirm("Cancel this invite and remove the chat?")) return;
  try {
    await fetch(`/api/threads/${encodeURIComponent(threadId)}/cancel-invite`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token }),
    });
  } catch {}
  delete inviteLinks[threadId];
  delete threadKeys[threadId];
  delete threadKeyB64[threadId];
  delete feedCache[threadId];
  activeId = null;
  await loadThreads();
  renderThreadList();
  document.getElementById("thread-view").classList.add("hidden");
  document.getElementById("thread-empty").classList.remove("hidden");
  showList();
}

// pendingInvitee returns the roster entry of a DM's other member when they haven't
// joined yet (keyless), so a caller can show their name — or null for a normal chat.
function pendingInvitee(t) {
  if (!t || t.kind !== "dm") return null;
  const other = (t.members || []).find((uid) => uid !== myUserId);
  const e = roster.find((x) => x.user_id === other);
  return e && !e.public_key ? e : null;
}

// The waiting-to-join state for a pending DM: a centered card (the feed + composer
// are hidden via the `.waiting` class while there's no one to talk to yet) showing
// the join link with copy, or a re-send button, plus cancel. Clears — restoring the
// normal feed/composer — once the invitee has joined.
function updatePendingBanner(t) {
  const view = document.getElementById("thread-view");
  let banner = document.getElementById("pending-banner");
  const invitee = pendingInvitee(t);
  if (!invitee) {
    view.classList.remove("waiting");
    if (banner) banner.remove();
    return;
  }
  view.classList.add("waiting");
  if (!banner) {
    banner = document.createElement("div");
    banner.id = "pending-banner";
    banner.className = "pending-banner";
    view.appendChild(banner); // feed/composer are hidden by .waiting, so order is moot
  }
  banner.innerHTML = "";
  const card = document.createElement("div");
  card.className = "pending-card";

  const msg = document.createElement("p");
  msg.textContent = `${invitee.label || "They"} hasn't joined yet. Share this link so they can — anyone with it can read this chat.`;
  card.appendChild(msg);

  const link = inviteLinks[t.id];
  if (link) {
    const box = document.createElement("div");
    box.className = "key-box mono";
    box.textContent = link;
    box.onclick = () => selectAllText(box);
    card.appendChild(box);
  }

  const row = document.createElement("div");
  row.className = "row";
  if (link) {
    const copyBtn = document.createElement("button");
    copyBtn.className = "secondary";
    copyBtn.textContent = "Copy link";
    copyBtn.onclick = () => copyToButton(link, copyBtn);
    row.appendChild(copyBtn);
  } else {
    const get = document.createElement("button");
    get.className = "secondary";
    get.textContent = "Get invite link";
    get.onclick = async () => {
      get.disabled = true;
      get.textContent = "Creating…";
      try {
        await resendInvite(t.id);
        updatePendingBanner(t);
      } catch {
        get.disabled = false;
        get.textContent = "Couldn't — try again";
      }
    };
    row.appendChild(get);
  }
  const cancel = document.createElement("button");
  cancel.className = "linkish danger";
  cancel.textContent = "Cancel invite";
  cancel.onclick = () => cancelInvitedChat(t.id);
  row.appendChild(cancel);
  card.appendChild(row);
  banner.appendChild(card);
}

// /join/<slug>#<secret> — the slug is cosmetic; the secret is the whole key.
function inviteLink(name, T) {
  // Neutral slug: the invitee's name rides in the #fragment (never sent to the
  // server), not the path — so opening a join link reveals no name to the server.
  return `${location.origin}/join/join#${buildInviteFragment(T, name)}`;
}

function selectAllText(el) {
  const range = document.createRange();
  range.selectNodeContents(el);
  const sel = getSelection();
  sel.removeAllRanges();
  sel.addRange(range);
}

async function copyToButton(text, btn) {
  const label = btn.textContent;
  try {
    await navigator.clipboard.writeText(text);
    btn.textContent = "Link copied ✓";
  } catch {
    btn.textContent = "Select the link above to copy";
  }
  setTimeout(() => (btn.textContent = label), 2000);
}

// ---- add a device -------------------------------------------------------

async function addDevice() {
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
    link = `${location.origin}/join/join#${buildInviteFragment(T, session.name)}`;
  } catch {
    return alert("Couldn't create a device link. Try again.");
  }
  const backdrop = modal();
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
  row.appendChild(done);
  card.appendChild(h);
  card.appendChild(note);
  card.appendChild(qr);
  card.appendChild(box);
  card.appendChild(row);
}

// ---- avatars + profile --------------------------------------------------

// A stable colour from a name, so each person's initial circle is consistent.
function avatarColor(name) {
  let h = 0;
  for (const ch of name || "?") h = (h * 31 + ch.charCodeAt(0)) >>> 0;
  return `hsl(${h % 360} 55% 52%)`;
}
// Paint an initials circle; if a photo `loader` (() => Promise<url|null>) is given,
// swap the photo in once it resolves.
// Paints initials immediately, then the photo (if any) when its loader resolves.
// Returns a promise of the photo URL (or null), so callers can react to it —
// e.g. the header avatar wires a tap-to-zoom only when there's a real photo.
function paintAvatar(el, name, loader) {
  el.style.backgroundImage = "";
  el.textContent = ((name || "?").trim().charAt(0) || "?").toUpperCase();
  el.style.background = avatarColor(name);
  el.style.backgroundSize = "cover";
  el.style.backgroundPosition = "center";
  if (!loader) return Promise.resolve(null);
  return loader().then((url) => {
    if (url) {
      el.textContent = "";
      el.style.backgroundImage = `url(${url})`;
    }
    return url || null;
  });
}
function avatarEl(name, loader) {
  const el = document.createElement("span");
  el.className = "avatar";
  paintAvatar(el, name, loader);
  return el;
}

// Edit profile: avatar (photo or initials) + screen name.
function editProfile() {
  const backdrop = modal();
  const card = backdrop.querySelector(".sheet");
  const h = document.createElement("h2");
  h.textContent = "Edit profile";
  card.appendChild(h);

  const meAvatar = () => avatarFor(myUserId);
  const av = avatarEl(session.name, meAvatar);
  av.classList.add("avatar-lg");
  const photoBtn = document.createElement("button");
  photoBtn.className = "linkish";
  photoBtn.type = "button";
  photoBtn.id = "me-photo-btn"; // so refreshProfilePhotoBtn() can flip it live
  photoBtn.textContent = instanceKey ? "Change photo" : "Photo syncing…";
  photoBtn.disabled = !instanceKey;
  // Don't just sit on "Photo syncing…": prod any online holder to wrap the key to
  // us now, then poll for it. Picks up live via refreshProfilePhotoBtn().
  if (!instanceKey) {
    fetch(`/api/instance-key/nudge?token=${encodeURIComponent(session.token)}`, { method: "POST" }).catch(() => {});
    pollForInstanceKey();
  }
  const photoInput = document.createElement("input");
  photoInput.type = "file";
  photoInput.accept = "image/*";
  photoInput.style.display = "none";
  photoBtn.onclick = () => photoInput.click();
  photoInput.onchange = async () => {
    const f = photoInput.files[0];
    photoInput.value = "";
    if (!f) return;
    photoBtn.disabled = true;
    photoBtn.textContent = "Uploading…";
    try {
      await uploadAvatar(f);
      delete avatarURLs[myUserId];
      paintAvatar(av, session.name, meAvatar);
      const me = document.getElementById("me-avatar");
      if (me) paintAvatar(me, session.name, meAvatar);
      photoBtn.textContent = "Change photo";
    } catch (e) {
      console.error(e);
      photoBtn.textContent = "Couldn't upload — try again";
    } finally {
      photoBtn.disabled = false;
    }
  };
  const avWrap = document.createElement("div");
  avWrap.style.cssText = "text-align:center;margin:6px 0 12px";
  avWrap.appendChild(av);
  avWrap.appendChild(document.createElement("br"));
  avWrap.appendChild(photoBtn);
  avWrap.appendChild(photoInput);
  card.appendChild(avWrap);

  const label = document.createElement("label");
  label.className = "field-label";
  label.textContent = "Screen name";
  const input = document.createElement("input");
  input.value = session.name;
  input.maxLength = 32;
  input.addEventListener("input", () => paintAvatar(av, input.value || "?", meAvatar));
  card.appendChild(label);
  card.appendChild(input);

  const foot = document.createElement("div");
  foot.className = "sheet-foot";
  const cancel = document.createElement("button");
  cancel.className = "secondary";
  cancel.textContent = "Cancel";
  cancel.onclick = () => backdrop.remove();
  const save = document.createElement("button");
  save.textContent = "Save";
  save.onclick = () => {
    const next = input.value.trim();
    if (next && next !== session.name) {
      session.name = next.slice(0, 32);
      localStorage.setItem(SESSION_KEY, JSON.stringify(session));
      const me = document.getElementById("me-avatar");
      if (me) paintAvatar(me, session.name, meAvatar);
    }
    backdrop.remove();
  };
  foot.appendChild(cancel);
  foot.appendChild(save);
  card.appendChild(foot);
  input.focus();
}

// Encrypt a profile photo with the instance key, upload it, and point the user's
// avatar at the blob. Downscaled small; readable by every member, never the server.
async function uploadAvatar(file) {
  if (!instanceKey) throw new Error("no instance key");
  const { bytes } = await processImage(file, 400);
  if (bytes.length > MAX_UPLOAD) throw new Error("too big");
  const enc = await encryptBytes(instanceKey, bytes);
  const res = await fetch(`/api/upload?token=${encodeURIComponent(session.token)}`, { method: "POST", body: enc });
  if (!res.ok) throw new Error("upload");
  const { id } = await res.json();
  await fetch("/api/avatar", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ token: session.token, blob_id: id }),
  });
  const me = roster.find((e) => e.user_id === myUserId);
  if (me) me.avatar = id; // so avatarFor() picks it up immediately
}

async function leave() {
  // How many devices hold this account's key? Signing out the LAST one loses the key
  // — and every chat encrypted to it — for good (there's no server-side copy).
  let count = 1;
  try {
    const me = await (await fetch(`/api/me?token=${encodeURIComponent(session.token)}`)).json();
    if (typeof me.device_count === "number") count = me.device_count;
  } catch {}

  if (count > 1) {
    if (confirm("Sign out on this device? Your other devices stay signed in.")) doSignout();
    return;
  }

  // Only device: warn hard and offer to save a backup link first.
  const backdrop = modal();
  const card = backdrop.querySelector(".sheet");
  const h = document.createElement("h2");
  h.textContent = "Sign out of your only device?";
  const p = document.createElement("p");
  p.className = "sub";
  p.textContent =
    "Your chats are encrypted to a key that lives only on this device. Sign out and you'll lose access to them for good — there's no way to recover it. Save a backup link first so you can get back in.";
  const foot = document.createElement("div");
  foot.className = "sheet-foot";
  const out = document.createElement("button");
  out.className = "secondary";
  out.textContent = "Sign out anyway";
  out.onclick = () => {
    backdrop.remove();
    doSignout();
  };
  const backup = document.createElement("button");
  backup.textContent = "Save a backup first";
  backup.onclick = () => {
    backdrop.remove();
    addDevice(); // save that link, then sign out later if you still want to
  };
  foot.appendChild(out);
  foot.appendChild(backup);
  card.appendChild(h);
  card.appendChild(p);
  card.appendChild(foot);
}

// Revoke this device's token server-side (so it stops counting / receiving push) and
// clear the local session.
function doSignout() {
  fetch("/api/device/signout", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ token: session.token }),
  })
    .catch(() => {})
    .finally(() => {
      localStorage.removeItem(SESSION_KEY);
      location.reload();
    });
}

// ---- onboarding: paste-to-join + iOS install ----------------------------

// Claim an invite secret: get a device token, set up the user keypair (generate
// for a new person; unwrap the shipped one for an added device), register the
// public key, and store the session.
async function claimInvite(T, name) {
  const { id, wrapKey, claimSecret } = await deriveInvite(T);
  const info = await (await fetch(`/api/key-invite/${encodeURIComponent(id)}`)).json();
  if (!info.ok) throw new Error("invite unavailable");
  let pub, priv, wrappedSelf = "";
  if (info.wrapped) {
    const payload = await decrypt(wrapKey, info.wrapped);
    if (payload.priv) {
      // Add-device link: it carries this user's own keypair.
      pub = payload.pub;
      priv = payload.priv;
    } else if (payload.threadKey) {
      // User invite: a new person joining into a DM — fresh keypair, and re-wrap the
      // DM key to it so we can read the chat straight away. (Paste-to-join only runs
      // with no existing session, so this is always a brand-new person.)
      const kp = await generateUserKeypair();
      pub = kp.publicKey;
      priv = kp.privateKey;
      wrappedSelf = await wrapThreadKey(payload.threadKey, pub);
    }
  }
  if (!pub) {
    const kp = await generateUserKeypair();
    pub = kp.publicKey;
    priv = kp.privateKey;
  }
  const claim = await (
    await fetch(`/api/key-invite/${encodeURIComponent(id)}/claim`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      // Name is never sent to the server — published encrypted after boot.
      body: JSON.stringify({ wrapped: wrappedSelf, claim_secret: claimSecret }),
    })
  ).json();
  if (!claim.ok || !claim.token) throw new Error("claim failed");
  await fetch("/api/pubkey", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ token: claim.token, public_key: pub }),
  });
  localStorage.setItem(SESSION_KEY, JSON.stringify({ token: claim.token, name, userPub: pub, userPriv: priv }));
  // Land straight in the DM this invite created (boot opens it).
  if (claim.thread_id) localStorage.setItem("lchat_open_thread", claim.thread_id);
}

function parseLink(text) {
  try {
    const u = new URL(text.trim());
    const frag = u.hash.slice(1);
    if (!frag) return null;
    const { T, name } = parseInviteFragment(frag);
    const slug = decodeURIComponent(u.pathname.split("/").filter(Boolean).pop() || "");
    return { T, name, slug };
  } catch {
    return null;
  }
}

function showNoInvite() {
  hideLoading();
  app.appendChild(tpl("noinvite-tpl"));
  const linkInput = document.getElementById("link");
  const nameInput = document.getElementById("name");
  const err = document.getElementById("join-err");
  const showErr = (m) => {
    err.textContent = m;
    err.classList.remove("hidden");
  };
  let joining = false;

  const reveal = () => {
    if (nameInput.classList.contains("hidden")) {
      nameInput.classList.remove("hidden");
      document.getElementById("join-intro").textContent = "Almost there — pick a screen name.";
      nameInput.focus();
    }
  };

  const onLink = async () => {
    const p = parseLink(linkInput.value);
    if (!p) return;
    if (p.name && !joining) {
      // Device-add link carries your name — join straight away.
      joining = true;
      try {
        await claimInvite(p.T, p.name);
        location.reload();
      } catch {
        joining = false;
        showErr("This link has been used or is no longer valid.");
      }
      return;
    }
    if (!nameInput.value.trim()) nameInput.value = p.slug || "";
    reveal();
  };
  linkInput.addEventListener("input", onLink);
  linkInput.addEventListener("change", onLink);

  document.getElementById("paste-join").onsubmit = async (e) => {
    e.preventDefault();
    err.classList.add("hidden");
    const p = parseLink(linkInput.value);
    if (!p) return showErr("That doesn't look like a valid invite link.");
    if (nameInput.classList.contains("hidden")) return reveal();
    const name = (p.name || nameInput.value).trim();
    if (!name) return showErr("Please enter a screen name.");
    if (joining) return;
    joining = true;
    try {
      await claimInvite(p.T, name);
      location.reload();
    } catch {
      joining = false;
      showErr("This invite has been used or is no longer valid.");
    }
  };

  // Returning member on a fresh browser: offer passkey restore alongside paste.
  const restoreRow = document.getElementById("restore-row");
  if (restoreRow && canRestore()) {
    restoreRow.style.display = "";
    document.getElementById("restore-btn").onclick = () => { launchRestore(); };
  }
}

function showA2HS(done) {
  hideLoading();
  app.innerHTML = "";
  app.appendChild(tpl("a2hs-tpl"));
  document.getElementById("a2hs-continue").onclick = () => {
    localStorage.setItem("lchat_a2hs", "done");
    app.innerHTML = "";
    done();
  };
}

// ---- helpers ------------------------------------------------------------

function loadSession() {
  try {
    const s = JSON.parse(localStorage.getItem(SESSION_KEY) || "null");
    if (s && s.token && s.name && s.userPub && s.userPriv) return s;
  } catch {}
  return null;
}

function tpl(id) {
  return document.getElementById(id).content.cloneNode(true);
}

// Render message text into `el` with auto-linking + inline formatting. Builds
// text nodes + a single wrapper element per token (never innerHTML) — XSS-safe.
const MARK_TAG = { b: "strong", i: "em", s: "s", code: "code" };
// ---- composer typeahead (:emoji and @mention) ---------------------------

// Recompute the autocomplete from the text before the caret. Opens the menu when
// the caret sits in a ":emoji" or "@mention" token with matches, else closes it.
function updateTypeahead() {
  const text = document.getElementById("text");
  if (!text) return closeTypeahead();
  const tok = composerToken(text.value, text.selectionStart);
  if (!tok) return closeTypeahead();
  const items = typeaheadItems(tok);
  if (!items.length) return closeTypeahead();
  typeahead = { kind: tok.kind, start: tok.start, items, index: 0 };
  renderTypeahead();
}

// Candidates for a composer token — shared by the web menu above and the native
// shell's strip (window.lchatNative.typeahead), so both rank identically.
function typeaheadItems(tok) {
  if (tok.kind === "command") {
    const q = tok.query.toLowerCase();
    const hasBot = threadHasBot(activeId); // bot commands only where a bot can answer them
    return commandCatalog()
      .filter((c) => (!c.bot || hasBot) && c.name.slice(1).toLowerCase().startsWith(q))
      .slice(0, 8)
      .map((c) => ({ command: c.name, desc: c.desc, args: c.args, insert: c.name + " " }));
  }
  if (tok.kind === "emoji") {
    return emojiMatches(tok.query, 8).map((m) => ({ glyph: m.emoji, code: m.code, insert: m.emoji }));
  }
  const q = tok.query.toLowerCase();
  return roster
    .filter((e) => e.user_id !== myUserId && e.label && e.label.toLowerCase().includes(q))
    .slice(0, 8)
    .map((e) => ({ name: e.label, userId: e.user_id, insert: "@" + e.label + " " }));
}

function renderTypeahead() {
  const box = document.getElementById("typeahead");
  if (!typeahead || !box) return;
  box.innerHTML = "";
  typeahead.items.forEach((it, i) => {
    const row = document.createElement("button");
    row.type = "button";
    row.className = "ta-item" + (i === typeahead.index ? " active" : "");
    row.setAttribute("role", "option");
    row.setAttribute("aria-selected", String(i === typeahead.index));
    if (typeahead.kind === "command") {
      const n = document.createElement("span");
      n.className = "ta-name";
      n.textContent = it.command + (it.args ? " " + it.args : "");
      row.appendChild(n);
      if (it.desc) {
        const d = document.createElement("span");
        d.className = "ta-desc";
        d.textContent = it.desc;
        row.appendChild(d);
      }
    } else if (typeahead.kind === "emoji") {
      const g = document.createElement("span");
      g.className = "ta-emoji";
      g.textContent = it.glyph;
      const c = document.createElement("span");
      c.className = "ta-code";
      c.textContent = ":" + it.code + ":";
      row.appendChild(g);
      row.appendChild(c);
    } else {
      row.appendChild(avatarEl(it.name, () => avatarFor(it.userId)));
      const n = document.createElement("span");
      n.className = "ta-name";
      n.textContent = it.name;
      row.appendChild(n);
    }
    // pointerdown fires before the textarea blurs, so the tap isn't lost.
    row.addEventListener("pointerdown", (e) => {
      e.preventDefault();
      typeahead.index = i;
      acceptTypeahead();
    });
    box.appendChild(row);
  });
  box.classList.remove("hidden");
}

function moveTypeahead(dir) {
  if (!typeahead) return;
  const n = typeahead.items.length;
  typeahead.index = (typeahead.index + dir + n) % n;
  renderTypeahead();
  document.getElementById("typeahead")?.children[typeahead.index]?.scrollIntoView({ block: "nearest" });
}

// Replace the token (trigger + query) with the chosen emoji/mention.
function acceptTypeahead() {
  const text = document.getElementById("text");
  if (!typeahead || !text) return;
  const it = typeahead.items[typeahead.index];
  const caret = text.selectionStart;
  const before = text.value.slice(0, typeahead.start);
  const after = text.value.slice(caret);
  text.value = before + it.insert + after;
  const pos = before.length + it.insert.length;
  text.setSelectionRange(pos, pos);
  closeTypeahead();
  text.dispatchEvent(new Event("input")); // resize + send-visibility + re-check token
  text.focus();
}

function closeTypeahead() {
  typeahead = null;
  const box = document.getElementById("typeahead");
  if (box) {
    box.classList.add("hidden");
    box.innerHTML = "";
  }
}

// ---- message text rendering ---------------------------------------------

function escapeRegExp(s) {
  return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

// Append a plain-text run, wrapping @mentions of known members in a chip. Names
// can contain spaces, so we match the actual roster labels (longest first)
// rather than a generic word; a mention must begin at a boundary so emails and
// mid-word "@" don't light up.
function appendTextWithMentions(el, text) {
  const labels = roster.map((e) => e.label).filter(Boolean).sort((a, b) => b.length - a.length);
  if (!labels.length) {
    el.appendChild(document.createTextNode(text));
    return;
  }
  const re = new RegExp("@(?:" + labels.map(escapeRegExp).join("|") + ")(?![\\w])", "g");
  let last = 0;
  let m;
  while ((m = re.exec(text))) {
    const prev = text[m.index - 1];
    if (prev !== undefined && /[\w@.]/.test(prev)) continue; // mid-word / email → not a mention
    if (m.index > last) el.appendChild(document.createTextNode(text.slice(last, m.index)));
    el.appendChild(buildMention(m[0]));
    last = m.index + m[0].length;
  }
  if (last < text.length) el.appendChild(document.createTextNode(text.slice(last)));
}

// A single "@Name" chip. When it resolves to a member other than you, it's
// tappable and opens a little menu (Message them). Otherwise it's just bold text.
function buildMention(display) {
  const entry = roster.find((e) => e.label === display.slice(1)); // strip the "@"
  const span = document.createElement("span");
  span.className = "mention";
  span.textContent = display;
  if (entry && entry.user_id !== myUserId) {
    span.classList.add("mention-link");
    span.setAttribute("role", "button");
    span.tabIndex = 0;
    const open = (e) => {
      e.preventDefault();
      e.stopPropagation();
      openMentionMenu(entry, span);
    };
    span.addEventListener("click", open);
    span.addEventListener("keydown", (e) => {
      if (e.key === "Enter" || e.key === " ") open(e);
    });
  }
  return span;
}

// Small menu anchored to a tapped @mention. One action for now — message the
// person (reopen the existing DM, or start one) — with room to grow.
function openMentionMenu(entry, anchor) {
  document.querySelector(".mention-menu")?.remove();
  const pop = document.createElement("div");
  pop.className = "mention-menu";
  const msg = document.createElement("button");
  msg.className = "mention-menu-item";
  msg.textContent = `Message ${entry.label}`;
  msg.onclick = async () => {
    pop.remove();
    const dm = existingDM(entry.user_id);
    if (dm) return openThread(dm.id);
    try {
      const id = await createThread([entry.user_id], { group: false });
      await loadThreads();
      renderThreadList();
      openThread(id);
    } catch (e) {
      console.error(e);
    }
  };
  pop.appendChild(msg);
  document.body.appendChild(pop);
  const r = anchor.getBoundingClientRect();
  pop.style.top = `${Math.max(8, r.top - pop.offsetHeight - 8)}px`;
  pop.style.left = `${Math.min(r.left, window.innerWidth - pop.offsetWidth - 8)}px`;
  const close = (e) => {
    if (!pop.contains(e.target)) {
      pop.remove();
      document.removeEventListener("pointerdown", close, true);
    }
  };
  setTimeout(() => document.addEventListener("pointerdown", close, true), 0);
}

function renderInline(el, text) {
  for (const t of richTokens(text)) {
    if (t.href) {
      const a = document.createElement("a");
      a.href = t.href;
      a.target = "_blank";
      a.rel = "noopener noreferrer";
      a.textContent = t.text;
      el.appendChild(a);
    } else if (t.mark) {
      const w = document.createElement(MARK_TAG[t.mark]);
      w.textContent = t.text;
      el.appendChild(w);
    } else {
      appendTextWithMentions(el, t.text);
    }
  }
}

// Block structure first (``` fences, > quotes), then inline formatting inside
// everything except code, which renders verbatim. Still no innerHTML anywhere.
function renderText(el, text) {
  for (const b of blockTokens(text)) {
    if (b.type === "code") {
      const pre = document.createElement("pre");
      const code = document.createElement("code");
      code.textContent = b.text;
      pre.appendChild(code);
      el.appendChild(pre);
    } else if (b.type === "quote") {
      const q = document.createElement("blockquote");
      renderInline(q, b.text);
      el.appendChild(q);
    } else {
      renderInline(el, b.text);
    }
  }
}

// A centered modal sheet. Click the backdrop or Esc to dismiss.
function modal() {
  const prevFocus = document.activeElement; // restored when the sheet closes
  const backdrop = document.createElement("div");
  backdrop.className = "overlay";
  const card = document.createElement("div");
  card.className = "card sheet";
  card.setAttribute("role", "dialog");
  card.setAttribute("aria-modal", "true");
  card.tabIndex = -1; // focusable as a fallback when there's no field/button
  backdrop.appendChild(card);
  const focusables = () =>
    [...card.querySelectorAll('a[href], button:not([disabled]), input, textarea, select, [tabindex]:not([tabindex="-1"])')].filter(
      (el) => el.offsetParent !== null
    );
  const close = () => {
    backdrop.remove();
    document.removeEventListener("keydown", onKey);
    if (prevFocus && prevFocus.focus) {
      try {
        prevFocus.focus();
      } catch {}
    }
  };
  const onKey = (e) => {
    if (e.key === "Escape") {
      close();
      return;
    }
    if (e.key === "Tab") {
      // Trap Tab within the sheet so keyboard/screen-reader users can't tab behind it.
      const f = focusables();
      if (!f.length) return;
      const first = f[0];
      const last = f[f.length - 1];
      if (e.shiftKey && document.activeElement === first) {
        e.preventDefault();
        last.focus();
      } else if (!e.shiftKey && document.activeElement === last) {
        e.preventDefault();
        first.focus();
      }
    }
  };
  backdrop.addEventListener("click", (e) => {
    if (e.target === backdrop) close();
  });
  document.addEventListener("keydown", onKey);
  document.body.appendChild(backdrop);
  // Move focus into the sheet once the caller has populated it — unless the caller
  // already focused something inside (e.g. a screen-name field).
  setTimeout(() => {
    if (!card.contains(document.activeElement)) (focusables()[0] || card).focus();
  }, 0);
  return backdrop;
}
