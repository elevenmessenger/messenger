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
  sealForPub,
  openSealed,
  pkcePair,
  bytesToB64url,
  b64urlToBytes,
  randomSecret,
  deriveInvite,
  bindMac,
  verifyBindMac,
  mintBrandingKey,
  deriveBrandingKey,
} from "/static/crypto.js";
import {
  shouldSend,
  fileAllowed,
  fileMime,
  fileIcon,
  normalizeTheme,
  normalizeAppearance,
  colorScheme,
  normalizeTextSize,
  TEXT_SIZES,
  DEFAULT_TEXT_SIZE,
  composerToken,
  pinnedFirst,
  ownMessage,
  sanitizeActions,
  memberCountLabel,
  onlineFilterKeeps,
  chatCategory,
  presenceLabel,
  displayNameFor,
  renameNotice,
  translateMentions,
  capAllows,
} from "/static/ui.js";
import { richTokens, blockTokens, firstLink, typingSummary, replySnippet, formatBytes, autoGroupTitle, nameList, membershipLine, emojiOnlyCount, youtubeId } from "/static/format.js";
import { emojify, emojiMatches } from "/static/emoji.js";
import { startBootScene, finishBootScene } from "/static/bootscene.js";
import { encodeBlurhash } from "/static/blurhash.js";
import { MESSAGE_TYPE_TYPING } from "/static/message.js";
import { createIntegrity } from "/static/integrity.js";
import {
  registerFloorCommand,
  setEmitTransport,
  setScheduleTransport,
  setEphemeralTransport,
  setStateSaver,
  setCurrentUser,
  setAppThreadResolver,
  setToast,
  setDefaultBot,
  setThreadHasBot,
  setThreadIsGroup,
  setThreadOwner,
  setThreadOpener,
  setHostBridge,
  setSpaceInfo,
  spaceInfo,
  setElevenTour,
  setSetupBridge,
  setupBridge,
  runCommand,
  parseCommand,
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
  appIsQuiet,
  appForType,
  appWantsChatView,
  appDefaultView,
  appChatOnly,
  appStateFor,
  personalApps,
  groupCapableApps,
  groupAppsFor,
  emitAppEvent,
  messageActionsFor,
  renderInline as renderAppLine,
  setCommandPanelObserver,
  closeCommandPanel,
  setMemoryStore,
  appGlyphInto,
  addCommandPanelObserver,
} from "/static/apps.js";
// Register the mini-apps (side-effect imports). Each is a single self-contained
// file (JS + its own CSS). Personal apps get their own sidebar thread; shared
// apps run inside a chat; system apps (the chat feed) are mounted explicitly.
import "/static/apps/todo.js";
import "/static/apps/remind.js";
import "/static/apps/bookmarks.js";
import "/static/apps/poll.js";
import "/static/apps/vault.js";
import "/static/apps/board.js";
import "/static/apps/connect.js";
import "/static/apps/dnsimple.js";
import "/static/apps/stripe.js";
import "/static/apps/hubspot.js";
import "/static/apps/github.js";
import "/static/apps/linear.js";
import { openThreadView } from "/static/apps/views.js"; // views: bot-created data surfaces (docs/views.md); also registers the app
import "/static/apps/emoji.js"; // /emoji — the command-panel reference app
import "/static/apps/gif.js"; // /gif — Giphy search in a command panel (bring-your-own key; posts via ctx.host.gif)
import { startTour } from "/static/apps/tutorial.js"; // also registers the /tutorial floor command
import { startSetup } from "/static/apps/setup.js"; // the first-run setup conversation (also registers its app)
import { startWelcome } from "/static/apps/welcome.js"; // the joiner welcome conversation (also registers its app)
import { planQuickForm } from "/static/apps/quickform.js"; // "Fill in a form instead" — values → verbs+records
import "/static/apps/admin.js"; // the admin panel (admin-only; opened via /admin or setup's chip)
import "/static/apps/appstudio.js"; // make + manage your own member apps (docs/member-apps.md)
import { openMemoryPanel } from "/static/apps/memory.js"; // /memory — the AI-memory scratchpad (docs/eleven-memory.md)
import { setHost as setChatAppHost, setConnected as setChatAppConnected, appendNotice, setNoticeTyping, feedGlideToBottom, scrollToMessage } from "/static/apps/chat.js";
import { SearchIndex, snippetFor } from "/static/search.js"; // message search over the local store (#586)
import { loadMemberApps, setMemberSeeder, setSurfaceRefresh, setMemberAdmin, recentLocalDeploy, pushTheme } from "/static/sandbox.js"; // member-built apps, run sandboxed (docs/member-apps.md)
import { parseInviteFragment, buildInviteFragment } from "/static/invite.js";
import { qrCanvas } from "/static/qrcode.js";
import { initBackupBanner, canRestore, launchRestore, checkRestoreReturn, launchEnrol, isEnrolled, deferBackupNudges } from "/static/backup.js";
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
// The local message store (#457): raw server responses cached in IndexedDB so
// reloads and thread switches paint instantly (and, later, search works). See
// store.js's header for the trust-boundary rationale (ciphertext only).
import {
  SNAP_VERSION,
  snapshotUsable,
  staleThreadIds,
  getSnapshot as storeGetSnapshot,
  putSnapshot as storePutSnapshot,
  getRecentMessages as storeRecentMessages,
  putMessages as storePutMessages,
  applyEditRow as storeApplyEdit,
  deleteMessageRow as storeDeleteMessage,
  clearThread as storeClearThread,
  cachedThreadIds as storeCachedThreadIds,
  wipeStore,
  allMessages as storeAllMessages,
  getBackfillMark as storeBackfillMark,
  runBackfill as storeRunBackfill,
} from "/static/store.js";
import { anyComposerHasText, formatAsYouTypePref, setFormatAsYouType, classicComposerPref, setClassicComposer } from "/static/composer.js";

const SESSION_KEY = "lchat_session";
const ACTIVE_KEY = "lchat_active"; // last-open thread id, so a refresh lands back in it
const isCoarse = matchMedia("(pointer: coarse)").matches;
const MAX_UPLOAD = 25 * 1024 * 1024; // matches the default upload cap (main.go)
// Video clips get a larger ceiling (Signal-style send-and-play). Matches the
// server's default LCHAT_MAX_UPLOAD_BYTES; a lower per-instance cap just means
// the server rejects the upload and the composer shows a "couldn't add" message.
const MAX_VIDEO_UPLOAD = 50 * 1024 * 1024;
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
  // Live-push the new theme to any mounted sandbox frames so they re-tint
  // in place, rather than waiting to be re-displayed.
  pushTheme();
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

// ---- text size ------------------------------------------------------------
// Desktop-only, like the Mac iMessage slider: the picked size drives the
// --msg-font-size variable (bubbles + composer). Touch devices skip all of
// this — they follow the system text size via -apple-system-body in style.css.
// Local preference only, same as the theme. The native Mac app sets the same
// variable from its own View-menu / Settings pref instead of this key.
const TEXT_SIZE_KEY = "lchat_text_size";
const currentTextSize = () => normalizeTextSize(localStorage.getItem(TEXT_SIZE_KEY));
function applyTextSize(px) {
  if (isCoarse) return;
  // At the default, clear the override so the stylesheet's value (and any
  // future retune of it) rules; only a deliberate choice pins an inline size.
  if (px === DEFAULT_TEXT_SIZE) document.documentElement.style.removeProperty("--msg-font-size");
  else document.documentElement.style.setProperty("--msg-font-size", px + "px");
}
function setTextSize(px) {
  localStorage.setItem(TEXT_SIZE_KEY, String(px));
  applyTextSize(px);
}
applyTextSize(currentTextSize());

// ---- split view divider ----------------------------------------------------
// Desktop-only Chat|Interface split (see the [data-app-view="split"] CSS):
// #app-split-divider lets a member drag the boundary between #app-pane and
// #interface-pane. The ratio is a local preference, same pattern as the theme
// and text size — applied as a CSS custom property the split CSS reads.
const SPLIT_RATIO_KEY = "lchat_split_ratio";
const SPLIT_RATIO_MIN = 0.2;
const SPLIT_RATIO_MAX = 0.8;
const clampSplitRatio = (r) => Math.min(SPLIT_RATIO_MAX, Math.max(SPLIT_RATIO_MIN, r));
const currentSplitRatio = () => {
  const v = parseFloat(localStorage.getItem(SPLIT_RATIO_KEY));
  return Number.isFinite(v) ? clampSplitRatio(v) : 0.5;
};
function applySplitRatio(ratio) {
  document.documentElement.style.setProperty("--split-ratio", String(ratio));
  const divider = document.getElementById("app-split-divider");
  if (divider) divider.setAttribute("aria-valuenow", String(Math.round(ratio * 100)));
}
function setSplitRatio(ratio) {
  ratio = clampSplitRatio(ratio);
  localStorage.setItem(SPLIT_RATIO_KEY, String(ratio));
  applySplitRatio(ratio);
}
// #app-split-divider lives inside #app-tpl (cloned into the DOM by renderApp,
// below), so it doesn't exist yet at module load — applySplitRatio's element
// lookup is a no-op until renderApp calls wireSplitDivider().
function wireSplitDivider() {
  const divider = document.getElementById("app-split-divider");
  const container = document.getElementById("app-split");
  if (!divider || !container) return;
  applySplitRatio(currentSplitRatio());
  const step = 0.02;
  let startX = 0;
  let startRatio = 0.5;
  divider.addEventListener("pointerdown", (e) => {
    divider.setPointerCapture?.(e.pointerId);
    startX = e.clientX;
    startRatio = currentSplitRatio();
    divider.classList.add("dragging");
  });
  divider.addEventListener("pointermove", (e) => {
    if (!divider.classList.contains("dragging")) return;
    const rect = container.getBoundingClientRect();
    if (rect.width) setSplitRatio(startRatio + (e.clientX - startX) / rect.width);
  });
  const endDrag = (e) => {
    divider.classList.remove("dragging");
    divider.releasePointerCapture?.(e.pointerId);
  };
  divider.addEventListener("pointerup", endDrag);
  divider.addEventListener("pointercancel", endDrag);
  divider.addEventListener("dblclick", () => setSplitRatio(0.5));
  divider.addEventListener("keydown", (e) => {
    if (e.key === "ArrowLeft") setSplitRatio(currentSplitRatio() - step);
    else if (e.key === "ArrowRight") setSplitRatio(currentSplitRatio() + step);
    else if (e.key === "Home") setSplitRatio(SPLIT_RATIO_MIN);
    else if (e.key === "End") setSplitRatio(SPLIT_RATIO_MAX);
    else if (e.key === "Enter") setSplitRatio(0.5);
    else return;
    e.preventDefault();
  });
}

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
  // Start Eleven's guided tour in the thread the chip was tapped in (the welcome
  // DM). The tour renders as private notices via chat.js's appendNotice; the chip
  // stays as-is (returns null), since the tour appears below it in the feed.
  open_tutorial: () => (startTour((spec) => appendNotice(activeId, spec)), null),
  open_thread: (a) => (openThreadById(a.thread), null),
  // Open a bot-created view in this chat (docs/views.md): pins the view's
  // panel above the feed from state already folded here. Returns the in-place
  // line when the view isn't in the fold (yet) — never throws.
  open_view: (a) => openThreadView(activeId, a.view) || null,
  // The memory scratchpad, for the thread the chip was tapped in (the chip is
  // sidecar-attached on every remember/forget write — transparency + the door
  // in one tap). Returns null: the chip keeps its label for re-taps.
  open_memory: () => (openMemoryPanel(activeId), null),
  // Connected-service op: the tap IS the consent (a write chip's label carries
  // the manifest's confirm line). Lock the chip immediately so a double-tap
  // can't run the op twice; the run is async and its outcome lands as a private
  // notice in the thread the chip was tapped in.
  service_op: (a) => {
    const threadId = activeId;
    requestOp(a.service, a.op, a.args, a.access, 120000, "chip").then((res) =>
      // On failure: a plain-words line with the raw error QUOTED under it
      // (never dumped into the prose), and the bot follows up in-thread with
      // an explanation (the src:"chip" tag).
      appendNotice(
        threadId,
        res.ok ? { text: summarizeOpResult(a, res) } : { text: "That didn't work.", quote: res.error }
      )
    );
    return a.access === "write" ? "Confirmed ✓" : "Requested ✓";
  },
  // Run a slash command on THIS device — the tap is the permission ("add that
  // reminder"), and the command runs exactly where the member's apps live, so
  // /remind's time phrases parse in THEIR timezone. APP commands only: a bot
  // command or unknown verb is refused at the tap (parseCommand must resolve
  // to an owning app), and the app's own private reply ("I'll remind you…")
  // is the confirmation, rendered where the chip was tapped.
  run_command: (a) => {
    const threadId = activeId;
    const cmd = parseCommand(a.command, threadId);
    if (!cmd || !cmd.app) return "Not available here";
    runCommand(a.command, threadId, (r) => appendNotice(threadId, r));
    return "Done ✓";
  },
  // Research session: the tap consents to a short READ-ONLY look across the
  // named connected services; the bot's answer arrives as a normal reply in
  // this thread, so success needs no notice — only a failure to start does.
  service_research: (a) => {
    const threadId = activeId;
    requestResearch(a.services, a.goal).then((res) => {
      if (!res.ok) appendNotice(threadId, { text: "That didn't work.", quote: res.error });
    });
    return "Looking ✓";
  },
};

// A small, safe line for a completed service op. res.data can be a large JSON
// string from the provider — surface at most a name/id from it, never dump it.
function summarizeOpResult(a, res) {
  let text = `Done — ${a.op} on ${a.service} succeeded.`;
  if (typeof res.data === "string" && res.data) {
    try {
      const parsed = JSON.parse(res.data);
      const d = parsed && parsed.data ? parsed.data : parsed;
      const v = d && !Array.isArray(d) && (d.name || d.title || d.id);
      if (typeof v === "string" || typeof v === "number") text += ` (${String(v).slice(0, 200)})`;
      if (Array.isArray(d)) text = `Done — ${a.op} on ${a.service} returned ${d.length} item${d.length === 1 ? "" : "s"}.`;
    } catch {}
  }
  return text;
}
const chipLabel = (a) =>
  a.label ||
  {
    set_theme: `Switch to ${(THEME_META[a.theme] || {}).name || a.theme}`,
    set_appearance: { light: "Switch to light", dark: "Switch to dark", system: "Follow my device" }[a.appearance],
    open_theme_picker: "Open theme picker",
    open_profile: "Edit my profile",
    open_tutorial: "Take the tour",
    open_thread: "Open the chat",
    open_view: "Open the view",
    open_memory: "See what I remember",
    service_op: `Run ${a.op} on ${a.service}`,
    service_research: `Look at ${(a.services || []).join(" & ")} (read-only)`,
    // The command IS the label (ui.js strips any free label) — a run_command
    // chip can never claim one thing and run another.
    run_command: a.command,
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

  // Text size (desktop only — touch follows the system setting): the iMessage
  // slider, A…A over the sizes in ui.js. Applies live so the feed behind the
  // sheet previews the choice.
  if (!isCoarse) {
    const tsLabel = document.createElement("label");
    tsLabel.className = "field-label";
    tsLabel.textContent = "Text size";
    tsLabel.style.marginTop = "14px";
    card.appendChild(tsLabel);

    const row = document.createElement("div");
    row.className = "text-size-row";
    const small = document.createElement("span");
    small.className = "text-size-a small";
    small.textContent = "A";
    const slider = document.createElement("input");
    slider.type = "range";
    slider.min = "0";
    slider.max = String(TEXT_SIZES.length - 1);
    slider.step = "1";
    slider.value = String(TEXT_SIZES.indexOf(currentTextSize()));
    slider.setAttribute("aria-label", "Text size");
    slider.oninput = () => setTextSize(TEXT_SIZES[+slider.value]);
    const big = document.createElement("span");
    big.className = "text-size-a big";
    big.textContent = "A";
    row.append(small, slider, big);
    card.appendChild(row);
  }

  // Composer preferences (#531): "Format as you type" applies live to every
  // mounted composer; "Classic composer" (the plain-textarea escape hatch)
  // takes effect on the next thread open — reopening the current one here so
  // the choice is visible immediately.
  const composerLabel = document.createElement("label");
  composerLabel.className = "field-label";
  composerLabel.textContent = "Composer";
  composerLabel.style.marginTop = "14px";
  card.appendChild(composerLabel);
  const toggleRow = (labelText, checked, onchange) => {
    const row = document.createElement("label");
    row.className = "composer-pref-row";
    const box = document.createElement("input");
    box.type = "checkbox";
    box.checked = checked;
    box.onchange = () => onchange(box.checked);
    const txt = document.createElement("span");
    txt.textContent = labelText;
    row.append(box, txt);
    card.appendChild(row);
    return row;
  };
  toggleRow("Format as you type (**bold** becomes bold)", formatAsYouTypePref(), (on) => setFormatAsYouType(on));
  toggleRow("Classic plain-text composer", classicComposerPref(), (on) => {
    setClassicComposer(on);
    // Remount the open thread's pane so the switch is immediate. Parked panes
    // rebuild on their next open (appPaneCache entries are dropped).
    for (const k of Object.keys(appPaneCache)) delete appPaneCache[k];
    const active = localStorage.getItem(ACTIVE_KEY);
    if (active && typeof openThreadById === "function") openThreadById(active);
  });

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

// ---- sealed branding (docs/no-plaintext.md) -------------------------------
// On a sealed instance the space's name/description/photo/admin identity live
// in one server-held ciphertext blob, opened with the link-carried branding
// key B. Members hold B here (localStorage after a link or an instance-key
// unwrap); every minted invite link carries it in the #fragment.
let brandingB = null; // the short branding key (lowercase base32)
let brandingSalt = ""; // PBKDF2 salt for deriving from B (not secret)
let sealedBranding = null; // decrypted {name, description, admin_name, admin_email, avatar_alt, avatar_mime}
let serverBrandingSealed = false;

// bootstrapBranding: after keys are up, learn whether this instance is sealed
// and open the blob. B comes from localStorage (a link stashed it), else from
// the copy sealed under the instance key — so members never re-visit a link.
async function bootstrapBranding() {
  let g;
  try {
    g = await (await fetch(`/api/group?token=${encodeURIComponent(session.token)}`)).json();
  } catch {
    return;
  }
  if (!g || !g.sealed || !g.branding_blob) return;
  serverBrandingSealed = true;
  brandingSalt = g.branding_salt || "";
  try {
    brandingB = localStorage.getItem("lchat_branding_b") || null;
  } catch {}
  if (!brandingB && g.branding_key_sealed && instanceKey) {
    try {
      const opened = await decrypt(instanceKey, g.branding_key_sealed);
      if (opened && opened.b) {
        brandingB = opened.b;
        try {
          localStorage.setItem("lchat_branding_b", brandingB);
        } catch {}
      }
    } catch {}
  }
  if (!brandingB) return;
  try {
    const bKey = await deriveBrandingKey(brandingB, brandingSalt);
    sealedBranding = await decrypt(bKey, g.branding_blob);
  } catch {
    // Stale cached B — an unseal→re-seal mints a fresh key, and a device
    // still holding the old one would otherwise render generic forever (and
    // an admin device couldn't edit or unseal). The instance-key copy always
    // holds the CURRENT B: fall back to it and repair the cache.
    sealedBranding = null;
    if (g.branding_key_sealed && instanceKey) {
      try {
        const opened = await decrypt(instanceKey, g.branding_key_sealed);
        if (opened && opened.b && opened.b !== brandingB) {
          brandingB = opened.b;
          try {
            localStorage.setItem("lchat_branding_b", brandingB);
          } catch {}
          const bKey = await deriveBrandingKey(brandingB, brandingSalt);
          sealedBranding = await decrypt(bKey, g.branding_blob);
        }
      } catch {
        sealedBranding = null; // still undecryptable — surfaces stay generic
      }
    }
  }
  if (sealedBranding && sealedBranding.name) document.title = sealedBranding.name;
}

// resealBranding: the sealed counterpart of saveGroupSettings — merge the
// patch into the decrypted set, re-encrypt, and store. The plaintext setters
// 409 while sealed, so every edit routes through here.
async function resealBranding(patch) {
  if (!serverBrandingSealed || !sealedBranding || !brandingB || !instanceKey) return "error";
  // Mirror the plaintext setter's 1–60 rule — the server can't see inside the
  // blob to enforce it, so the sealed path validates here.
  if (patch.name !== undefined && (!patch.name.trim() || patch.name.length > 60)) return "invalid";
  const next = { ...sealedBranding, ...patch };
  try {
    const bKey = await deriveBrandingKey(brandingB, brandingSalt);
    const body = {
      branding_blob: await encrypt(bKey, next),
      branding_salt: brandingSalt,
      branding_key_sealed: await encrypt(instanceKey, { b: brandingB }),
    };
    const r = await fetch("/api/admin/branding/seal", {
      method: "POST",
      headers: { Authorization: "Bearer " + session.token, "Content-Type": "application/json" },
      body: JSON.stringify(body),
    });
    if (r.ok) {
      sealedBranding = next;
      if (next.name) document.title = next.name;
    }
    return r.ok ? "ok" : r.status === 400 ? "invalid" : "error";
  } catch {
    return "error";
  }
}

// sealServerPhoto: change the space photo while sealed — the plaintext upload
// endpoint 409s (deliberately), so the new bytes are encrypted under the
// branding key and ride a re-seal (which also carries the new mime + alt
// inside the blob). The sealed counterpart of pickServerPhoto's POST.
async function sealServerPhoto(bytes, mime, alt) {
  if (!serverBrandingSealed || !sealedBranding || !brandingB || !instanceKey) return false;
  try {
    const bKey = await deriveBrandingKey(brandingB, brandingSalt);
    const next = { ...sealedBranding, avatar_mime: mime || "image/jpeg" };
    if (alt !== undefined) next.avatar_alt = alt || "";
    const r = await fetch("/api/admin/branding/seal", {
      method: "POST",
      headers: { Authorization: "Bearer " + session.token, "Content-Type": "application/json" },
      body: JSON.stringify({
        branding_blob: await encrypt(bKey, next),
        branding_salt: brandingSalt,
        branding_key_sealed: await encrypt(instanceKey, { b: brandingB }),
        avatar_sealed: bytesToB64url(await encryptBytes(bKey, bytes)),
      }),
    });
    if (r.ok) sealedBranding = next;
    return r.ok;
  } catch {
    return false;
  }
}

// sealedServerAvatarURL: a displayable URL for the space photo when sealed —
// /api/server-avatar serves ciphertext, so fetch + decrypt to an object URL.
// Returns null when there's no photo or no key to open it.
async function sealedServerAvatarURL() {
  if (!serverBrandingSealed || !sealedBranding || !brandingB) return null;
  try {
    const resp = await fetch("/api/server-avatar");
    if (!resp.ok) return null;
    const bKey = await deriveBrandingKey(brandingB, brandingSalt);
    const photo = await decryptBytes(bKey, b64urlToBytes(await resp.text()));
    return URL.createObjectURL(new Blob([photo], { type: sealedBranding.avatar_mime || "image/jpeg" }));
  } catch {
    return null;
  }
}

// sealBrandingNow: flip this instance to sealed branding. Mints B, gathers the
// current plaintext set (including the photo bytes, re-encrypted under B),
// stores the blob + the instance-key-sealed copy of B, and the server clears
// every plaintext counterpart in the same request. Admin-gated server-side.
async function sealBrandingNow() {
  if (!instanceKey) return "error";
  try {
    const g = await (await fetch(`/api/group?token=${encodeURIComponent(session.token)}`)).json();
    if (g.sealed) return "ok";
    const b = mintBrandingKey();
    const salt = bytesToB64url(crypto.getRandomValues(new Uint8Array(16)));
    const bKey = await deriveBrandingKey(b, salt);
    const branding = {
      name: g.name || "",
      description: g.description || "",
      admin_name: g.admin_name || "",
      admin_email: g.admin_email || "",
      avatar_alt: g.avatar_alt || "",
      avatar_mime: "",
    };
    const body = {
      branding_salt: salt,
      branding_key_sealed: await encrypt(instanceKey, { b }),
    };
    if (g.avatar) {
      // The photo must ride the seal: the server clears a plaintext photo it
      // gets no sealed replacement for (it must never serve readable bytes
      // behind the sealed flag). So a failed fetch aborts — nothing has been
      // written yet, and the admin just retries.
      const resp = await fetch("/api/server-avatar");
      if (!resp.ok) return "error";
      branding.avatar_mime = resp.headers.get("Content-Type") || "image/jpeg";
      const bytes = new Uint8Array(await resp.arrayBuffer());
      body.avatar_sealed = bytesToB64url(await encryptBytes(bKey, bytes));
    }
    body.branding_blob = await encrypt(bKey, branding);
    const r = await fetch("/api/admin/branding/seal", {
      method: "POST",
      headers: { Authorization: "Bearer " + session.token, "Content-Type": "application/json" },
      body: JSON.stringify(body),
    });
    if (!r.ok) return r.status === 409 ? "ok" : "error";
    brandingB = b;
    brandingSalt = salt;
    sealedBranding = branding;
    serverBrandingSealed = true;
    try {
      localStorage.setItem("lchat_branding_b", b);
    } catch {}
    return "ok";
  } catch {
    return "error";
  }
}

// unsealBrandingNow: back to plaintext branding — the server can't decrypt, so
// we hand it the values we just decrypted. The sealed photo is cleared
// server-side (its bytes are useless in plaintext mode); the admin re-uploads.
async function unsealBrandingNow() {
  if (!serverBrandingSealed || !sealedBranding) return "error";
  try {
    const r = await fetch("/api/admin/branding/unseal", {
      method: "POST",
      headers: { Authorization: "Bearer " + session.token, "Content-Type": "application/json" },
      body: JSON.stringify({
        name: sealedBranding.name || "",
        description: sealedBranding.description || "",
        admin_name: sealedBranding.admin_name || "",
        admin_email: sealedBranding.admin_email || "",
        avatar_alt: sealedBranding.avatar_alt || "",
      }),
    });
    if (!r.ok) return "error";
    serverBrandingSealed = false;
    sealedBranding = null;
    brandingB = null;
    try {
      localStorage.removeItem("lchat_branding_b");
    } catch {}
    return "ok";
  } catch {
    return "error";
  }
}
// Tiers — "access levels" in every UI surface: admin-curated member sets,
// each with its own key on the instance-key pattern (docs/community-and-tiers.md).
let tiers = []; // /api/tiers rows, personalised to this user
const tierKeys = {}; // tier id -> CryptoKey
const tierKeyB64 = {}; // tier id -> raw base64url (kept to wrap for others)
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

// The UI icon set (web/static/icons.js — Lucide idiom, docs/icons.md).
import { ICON_REPLY, ICON_X, ICON_EDIT, ICON_REACT, ICON_TRASH, ICON_PLAY, ICON_PIN, ICON_MUTE, ICON_REPORT, ICON_COPY, ICON_CHEVRON_LEFT, ICON_MORE_VERTICAL, ICON_BRAIN, ICON_WRENCH } from "/static/icons.js";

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
// For a GROUP chat with apps added (see groupAppsFor): which added app its
// Interface pane shows. Sticks per thread for the session, like appThreadView.
const groupAppView = {}; // thread id -> app name
const threadPreview = {}; // thread id -> last-message snippet
// The decrypted payload each snippet came from, so previews can re-derive when
// names arrive/change (boot computes them before labels + nicknames decrypt).
const previewPayload = {};
// Pending-invite links, keyed by the (pending DM) thread id. Only known in the
// session that minted them — the secret never reaches the server, so it can't be
// recovered after a reload (the pending chat offers "re-send" to mint a fresh one).
const inviteLinks = {};
const unread = {}; // thread id -> bool
// thread id -> read watermark (the newest message time we've read, in server
// seconds). Synced from the server so "read on one device" clears the dot on
// the others; advanced locally first so the UI never waits on the POST.
const readMarks = {};
const hidden = {}; // thread id -> bool: closed (hidden from the list), synced from the server
const pinned = {}; // thread id -> bool: pinned to the top of the list, synced from the server
const muted = {}; // thread id -> bool: muted (no notifications), synced from the server
const dmClosed = {}; // thread id -> bool: DM ended by either party (server-enforced)
let chatFilter = ""; // lowercased substring filtering the thread list (search box)
// The funnel menu beside search: online-only plus category checkboxes. All
// categories on + online off = the unfiltered default (funnel unhighlighted).
const chatFilters = { online: false, people: true, bots: true, apps: true };
let activeId = null;
let pendingJoinThread = null; // the DM a fresh invite created — the welcome conversation offers it at the end
let ws = null;
let everConnected = false; // has the socket ever opened? (distinguishes reconnect from first connect)
let wsConnected = false; // is the socket open right now? (gates the send button while reconnecting)
let pingTimer = null; // keepalive ping interval while the socket is open
let reconnectStatusTimer = null; // delays the "Reconnecting…" pill past a brief blip

// Custom-app import race: this const must initialize BEFORE route() below runs
// boot() synchronously, or loadCustomApps hits its own const in the temporal
// dead zone and every custom app silently skips on a same-tick boot.
const CUSTOM_APPS_TIMEOUT_MS = 4000;

// The boot loading scene (smoke, dust, and an unseen meter climbing to
// eleven) lives in bootscene.js — boot() starts it, hideLoading() finishes it.
// Paths that never start it (embed, signed-out, A2HS) get 0 back and just fade.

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

// Custom apps: modules the server sideloads (LCHAT_APPS_DIR) register through
// the same defineApp() the compiled-in apps use — the /api/apps manifest lists
// them and each is dynamic-imported here, BEFORE the first render, so
// registration (typeOwner, personalApps) is complete when folding starts. A
// broken or slow custom app must never block or white-screen boot: every
// import failure is contained to a console.error, and the whole phase races a
// short timeout so boot proceeds regardless. (Its timeout const is declared up
// by route()'s invocation — see the TDZ note there.)
async function loadCustomApps() {
  try {
    const load = (async () => {
      const r = await fetch("/api/apps");
      if (!r.ok) return;
      const { apps } = await r.json();
      await Promise.all(
        (apps || []).map((a) =>
          import(a.url).catch((e) => console.error(`custom app "${a.name}" failed to load:`, e)),
        ),
      );
    })();
    await Promise.race([load, new Promise((res) => setTimeout(res, CUSTOM_APPS_TIMEOUT_MS))]);
  } catch (e) {
    console.error("custom apps skipped:", e);
  }
}

// Member-built apps (sandbox.js): fetch + decrypt + register the sandboxed
// proxies. Time-boxed like loadCustomApps — registration is a boot dependency
// (thread rendering + live folds need the proxies), but a slow fetch must
// never hold the whole app hostage. No-op until the instance key is here.
// Give the sandbox host what it needs from the shell: seed an app-thread's
// snapshot before an off-thread command runs (so the frame's getState is
// accurate), and repaint surfaces after companion chat projections fold in.
setMemberSeeder(seedAppState);
setSurfaceRefresh((tid) => {
  if (tid === activeId) renderActiveSurfaces();
});
// App Studio's privileged context: the token + instance key it needs to
// encrypt/deploy member apps, plus an opener to launch one. An accessor, so it
// always reads the live instance key (which arrives after boot).
setMemberAdmin(() => ({
  token: session.token,
  instanceKey,
  uid: myUserId,
  name: session.name,
  openApp: async (name) => {
    const id = await resolveAppThread(name);
    if (id) openThread(id);
  },
}));

async function loadMemberAppsNow() {
  try {
    const load = loadMemberApps({
      token: session.token,
      instanceKey,
      authorName: (uid) => {
        const l = rosterLabel(uid);
        return l === "Someone" ? "" : l;
      },
    });
    await Promise.race([load, new Promise((res) => setTimeout(res, CUSTOM_APPS_TIMEOUT_MS))]);
  } catch (e) {
    console.error("member apps skipped:", e);
  }
}

// ---- local-store boot cache (#457) ----------------------------------------
// The raw server responses the last boot saw, cloned at fetch time (before any
// apply-side decryption touches them) and persisted as one snapshot. On the
// next load, hydrateFromCache() replays them through the same apply pipeline —
// instant paint, zero network — then the real fetches reconcile.
const bootRaw = { threads: null, roster: null, nick: null, tiers: null, instance: null };
let cachePainted = false; // a cached paint happened; network failures must not blank it
let snapTimer = null;
function scheduleStoreSnapshot() {
  if (embed || !bootRaw.threads || !bootRaw.roster) return;
  clearTimeout(snapTimer);
  snapTimer = setTimeout(() => {
    storePutSnapshot({
      v: SNAP_VERSION,
      ts: Date.now(),
      // Bind the snapshot to this session's identity: a claim flow can replace
      // lchat_session without a sign-out (add-device, paste-to-join), and the
      // next boot must not hydrate the previous person's cache.
      owner: session.userPub || "",
      threads: bootRaw.threads,
      roster: bootRaw.roster,
      nick: bootRaw.nick,
      tiers: bootRaw.tiers,
      instance: bootRaw.instance,
    }).catch(() => {});
  }, 1500);
}

// Paint the whole app from the cached snapshot: same apply pipeline, no
// network. Returns true when the shell painted (the boot scene then stays
// down and the reveal has already happened). Any failure means "no cache" —
// boot proceeds exactly as it always has.
async function hydrateFromCache() {
  if (embed) return false;
  let snap = null;
  try {
    snap = await storeGetSnapshot();
  } catch {}
  if (!snapshotUsable(snap)) return false;
  // A different member's leftovers (session replaced by a claim flow, no
  // sign-out): their ciphertext is useless to this key anyway — wipe, don't
  // hydrate a cache that can only render undecryptable rows.
  if (snap.owner !== (session.userPub || "")) {
    wipeStore().catch(() => {});
    return false;
  }
  try {
    await applyRoster(snap.roster);
    if (snap.instance && snap.instance.wrapped) {
      try {
        instanceKeyB64 = await unwrapThreadKey(snap.instance.wrapped, session.userPriv);
        instanceKey = await importKey(instanceKeyB64);
      } catch {}
    }
    if (snap.nick) {
      const n = await applyNicknamesBody(snap.nick).catch(() => null);
      if (n) nicknames = n;
    }
    if (Array.isArray(snap.tiers)) await applyTiers(snap.tiers, false);
    await applyThreads(snap.threads);
    await decryptRosterLabels();
    await recomputeThreadNames();
    const opened = renderApp(); // the initial thread's feed folds from the store
    connectWS(); // live frames flow into the cached paint immediately
    // A failed initial open (e.g. offline + a never-cached thread) still leaves
    // a usable shell — reveal rather than fall back to the boot scene.
    await Promise.resolve(opened).catch(() => {});
    cachePainted = true;
    hideLoading();
    return true;
  } catch (e) {
    console.error("hydrate from cache", e);
    return cachePainted;
  }
}

async function boot() {
  try {
    // An instant paint from the local snapshot, when one exists. The boot
    // scene is first-run theatre: it only shows when there's nothing to paint.
    const painted = await hydrateFromCache();
    if (!painted) startBootScene();
    if (navigator.storage && navigator.storage.persist) navigator.storage.persist().catch(() => {});
    await loadCustomApps();
    await ensurePubkey();
    // Role + first-run state, fetched in parallel with the heavy loads:
    // maybeStartSetup awaits it at the end, and on first run the loading cover
    // holds until Eleven's conversation is open (no flash of an empty home).
    // Time-boxed: a stalled /api/me must never hold the reveal hostage for
    // everyone — on timeout the app opens normally and setup retries next load.
    const mePromise = Promise.race([
      fetch(`/api/me?token=${encodeURIComponent(session.token)}`)
        .then((r) => r.json())
        .catch(() => null),
      new Promise((resolve) => setTimeout(() => resolve(null), 4000)),
    ]);
    await loadRoster();
    // Nicknames need only our own keypair (not the instance key), so they load
    // alongside — before thread titles are derived below. Time-boxed: a stalled
    // /api/nicknames must not hold the reveal hostage — on timeout the app
    // opens with published names, and repaints when the fetch finally lands
    // (the thread-list check skips the repaint when it landed pre-paint).
    const nickLoad = loadNicknames().then(() => {
      if (document.getElementById("thread-list")) refreshNamesUI();
    });
    // Muted people ride the same sealed-blob shape; a late arrival just means
    // a few bubbles unfold on the repaint that follows.
    loadModPrefs().then(() => {
      syncThreadKeysToSW();
      renderActiveSurfaces();
    });
    loadBlocks(); // the profile card's Block/Unblock state

    await Promise.all([setupInstanceKey(), loadThreads(), Promise.race([nickLoad, new Promise((res) => setTimeout(res, 3000))])]);
    await bootstrapBranding(); // sealed instances: open the branding blob (needs the instance key for first-time B)
    await loadTiers(); // before the re-fold: gated groups unwrap via tier keys
    // The loads race: when the thread list landed first, any open group (key
    // under the instance key or a tier key) was skipped — fold it in now.
    if (threads.some((t) => t.open_key && !threadKeys[t.id])) await loadThreads();
    // Member-built apps are sealed under the instance key, so they can only
    // register now (a late-arriving key retries from onInstanceKeyReady).
    // Before renderApp + connectWS on purpose: their threads and live events
    // need the proxies in the registry.
    await loadMemberAppsNow();
    // Names are encrypted under the instance key, which is only ready now — decrypt
    // the roster and publish our own (new joiner, or migrating an old plaintext name).
    await decryptRosterLabels();
    await recomputeThreadNames(); // titles were cached (by loadThreads) before the key was ready
    syncThreadKeysToSW(); // and so were the SW's notification titles
    await publishMyLabel();
    if (!painted) {
      const opened = renderApp(); // paints the shell; opens the initial thread (async)
      connectWS();
      // Reveal only once the initial feed is loaded + scrolled — so the first
      // paint is the finished layout, not an empty feed that then jumps to the
      // bottom.
      await opened;
    } else {
      // The shell painted from the snapshot before these loads ran — refresh
      // its surfaces with server truth (folds dedupe; renders are idempotent).
      // No catch-up here: the cached open already reconciled the active feed
      // (openAppThreadView fires one on its cache path, and its network path
      // IS a fresh fetch) — a second identical fetch would be pure waste.
      renderThreadList();
      refreshNamesUI();
      // Member/custom apps register only in the loads above — a cached open of
      // one of their threads mounted BEFORE registration and drew nothing
      // (renderMiniApp on an unknown app is a no-op over a cleared pane).
      // An empty pane with an active thread is exactly that case: mount it
      // again now the registry is complete.
      const pane = document.getElementById("app-pane");
      if (activeId && pane && !pane.childNodes.length && renderAppFor(activeId)) {
        delete appPaneCache[activeId];
        await openAppThreadView(activeId, ++openSeq, renderAppFor(activeId), threadApp[activeId] || null);
      }
    }
    registerSW(session); // best-effort; subscribes if notifications already on
    startHeartbeat();
    // The backup banner is initialised inside maybeStartSetup (below): while the
    // setup conversation runs, backup messaging is Eleven's — one voice.
    // Tapping a notification while a tab is already open posts us the thread to
    // open (the SW can't navigate a live SPA) — jump straight to it.
    if (navigator.serviceWorker) {
      navigator.serviceWorker.addEventListener("message", (e) => {
        if (e.data && e.data.type === "open-thread" && e.data.thread) openThreadById(e.data.thread);
      });
    }
    // First-run: open the admin's setup conversation before the reveal, so the
    // first thing an admin ever sees IS the chat with Eleven (no-op otherwise).
    await maybeStartSetup(mePromise);
    // A freshly-joined member gets Eleven's welcome instead (mutually exclusive
    // with admin setup — a setup claim never sets the welcome marker).
    await maybeStartWelcome();
  } catch (e) {
    console.error(e);
    // A failed network boot over a successful cached paint is the OFFLINE case
    // working as designed — the app stays readable; never blank it.
    if (!cachePainted) {
      app.innerHTML =
        `<div class="center"><div class="card"><h1>Something went wrong</h1>` +
        `<p>Couldn't load your chats. Try reloading.</p></div></div>`;
    }
  } finally {
    hideLoading();
  }
}

// Fade out and remove the full-screen loading cover (shown until the app's first
// meaningful paint). Idempotent — safe to call from any entry path. The cover
// assembles in stages (bootscene.js), and the reveal waits out whatever it had
// time to show: a posed brand gets its beat, a quote its read, the full scene
// its punch to eleven.
function hideLoading() {
  const el = document.getElementById("app-loading");
  if (!el) return;
  const clicked = finishBootScene(); // the dwell the staged cover is owed — let it land
  setTimeout(() => {
    // cover-out, NOT the global .hidden — that's display:none !important and
    // would snap the cover off with no cross-fade.
    el.classList.add("cover-out");
    setTimeout(() => el.remove(), 400); // after the CSS fade (0.35s with .scene-out)
  }, clicked);
}

// Embed bootstrap: render a single thread's feed for the native shell. Skips the
// normal roster/instance/thread *unwrap* path (the webview has no user private key)
// — native already unwrapped this thread's key and handed it over. Everything past
// that (feed render, send, reactions, edits, typing, attachments) is reused as-is.
async function bootEmbed() {
  document.body.classList.add("native-embed");
  // Command-host pages collapse to just the panel (style.css .command-host
  // rules) — classed before the first render so the feed never flashes.
  if (embed.mode === "command") document.body.classList.add("command-host");
  try {
    // The native shell can land straight in a custom app's thread, so the
    // embed path needs registration complete before its render too.
    await loadCustomApps();
    myUserId = embed.myUserId || "";
    setCurrentUser(myUserId, session.name || "New member");
    await loadRoster(); // token-only; gives sender labels + profile photos
    if (embed.instanceKey) {
      try {
        instanceKeyB64 = embed.instanceKey;
        instanceKey = await importKey(embed.instanceKey);
      } catch {}
    }
    // Per-viewer names (#577): the embed never holds userPriv, so it can't
    // open the nicknames blob — the native shell (which can) hands the
    // RESOLVED uid → name map over the bridge instead. Fold it in as
    // display-only overrides (seen = name: names render; the rename prompt
    // stays native chrome's job — updateRenameBanner bails in embeds).
    const applyEmbedNames = (map) => {
      for (const [uid, name] of Object.entries(map || {})) {
        if (name) nicknames[uid] = { name, seen: name };
      }
    };
    applyEmbedNames(embed.names);
    // The seed is baked at webview creation and parked webviews outlive a
    // rename — the native shell pushes fresh maps here after each fold.
    window.__lchatSetNames = (map) => applyEmbedNames(map);
    // The native shell can land straight in a member app's thread too — the
    // sandboxed proxies must be registered before the render below.
    await loadMemberAppsNow();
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
    // 🤖 The native shell can ask for a specific view — its companion split
    // renders chat NATIVELY and embeds this page purely as the app's
    // interface, so without this the pane would default to the chat view and
    // show a second, redundant web chat beside the native one. Chat-only apps
    // (the welcome conversation) have no Interface — the chat view stands.
    if (embed.view && threadApp[tid] && !appChatOnly(threadApp[tid])) appThreadView[tid] = embed.view;
    // 🤖 A GROUP's shared app pane: the native shell names which added app to
    // show (its own header switch renders chat natively, so this page is
    // purely that app's interface). Assigned directly — the groupapps fold
    // hasn't run yet, so setAppThreadView's guard would reject it here; the
    // open below folds state and refreshGroupAppsUI applies the view.
    if (embed.app) {
      groupAppView[tid] = embed.app;
      appThreadView[tid] = "interface";
    }
    renderApp();
    await openThread(tid);
    connectWS();
    installNativeBridge();
    // Command-host mode (the Mac shell's panel webview): this page exists to
    // RUN slash commands and show their panels — the native feed renders the
    // chat itself. See installCommandHost.
    if (embed.mode === "command") installCommandHost(tid);
    startHeartbeat();
    // The pane has real content now — the native shell drops its loading
    // veil on this (didFinish fires long before the app has painted).
    nativePost({ ready: true });
  } catch (e) {
    console.error(e);
    nativePost({ error: "Couldn't open this chat." });
  } finally {
    hideLoading();
  }
}

// The bridge the native composer drives: forward typed text and staged photos into
// the one crypto/WebSocket path (shell.js). Mirrors the hooks ChatView's WebBridge
// calls; staged-attachment state + errors are posted back on the "lchat" handler.
function installNativeBridge() {
  window.lchatNative = {
    // Returns whether the text was accepted (socket open + something to send), so
    // the native field knows whether to clear itself. When the chat app drives
    // this thread, the app's composer handlers take over (same contract).
    sendText(text) {
      if (!ws || ws.readyState !== WebSocket.OPEN) return false;
      if (chatAppNative) return chatAppNative.sendText(text);
      return false;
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
    },
    // The native edit banner's ✕ — drops edit mode (cancelEdit posts
    // {editing: null} back so the native banner + prefilled composer clear).
    cancelEdit() {
      if (chatAppNative) return chatAppNative.cancelEdit();
      cancelEdit();
    },
    // Switch a companion app-thread between its Chat and Interface views —
    // the native header's toggle drives this (the web's own header toggle
    // isn't rendered in embed, so without it the second view is unreachable
    // on iOS). No-op for non-app threads (setAppThreadView guards).
    setAppView(view) {
      const tid = embed && embed.threadId;
      if (!tid) return;
      setAppThreadView(tid, view === "interface" ? "interface" : "chat");
    },
    // Swap which of a GROUP's added apps the Interface pane shows — the native
    // header's app dropdown drives this without a page reload (the pane
    // re-renders from already-folded state). Unknown names stay inert:
    // renderGroupAppPane resolves via groupAppsFor, which filters to the
    // catalog of group-capable apps.
    setGroupApp(app) {
      const tid = embed && embed.threadId;
      if (!tid || typeof app !== "string" || !app) return;
      groupAppView[tid] = app;
      appThreadView[tid] = "interface";
      refreshGroupAppsUI(tid);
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

// ---- command host (embed.mode === "command") -------------------------------
//
// The native Mac shell renders chat NATIVELY, so it has no JS command engine —
// this page is that engine, one per thread: the shell keeps it hidden, forwards
// a typed slash command to window.lchatNative.runCommand, and reveals the
// webview only while a panel is showing (body.command-host CSS collapses
// everything except the .cmd-panel, so the webview IS the panel). Private
// replies post back as {notice} for the shell to render inline; panel
// visibility and height post as {panel}; a panel's insertText already posts
// {composerInsert} (chat.js) for the shell's own composer.
function installCommandHost(tid) {
  // Content height for the shell's frame. scrollHeight is the content EXTENT,
  // immune to the max-height clamp and to the webview being 0-tall while
  // hidden — the one measurement that works before the shell reveals it.
  const measure = () => {
    const body = document.querySelector(".cmd-panel-body");
    const head = document.querySelector(".cmd-panel-head");
    return Math.min(600, (body ? body.scrollHeight : 200) + (head ? head.offsetHeight : 26) + 12);
  };
  const postPanel = (spec) => {
    if (!spec) return nativePost({ panel: null });
    // Measure synchronously — scrollHeight forces layout, and this page is
    // DETACHED from the native view hierarchy until the shell reveals it, so
    // a requestAnimationFrame here never fires (WebKit suspends rendering
    // callbacks for unparented webviews) and the panel would deadlock hidden.
    // Timers still run detached, so the late re-measure (fonts, images, and
    // the real width once the shell attaches the frame) uses setTimeout.
    nativePost({
      panel: {
        title: spec.title || (spec.sender && spec.sender.name) || "",
        height: measure(),
        // The app's animation choice (animate: false = appear instantly) —
        // in command-host mode the NATIVE shell owns the reveal, so the flag
        // rides the post instead of easing in-page (see panelEases, chat.js).
        animate: spec.animate !== false,
      },
    });
    setTimeout(() => nativePost({ panelHeight: measure() }), 350);
  };
  setCommandPanelObserver((threadId, spec) => {
    if (threadId === tid) postPanel(spec);
  });
  // The shell can't see this page's console, so surface page-side failures as
  // {error} posts — they land in the native unified log (CommandHost).
  window.addEventListener("error", (e) => nativePost({ error: "page: " + (e.message || "error") }));
  window.addEventListener("unhandledrejection", (e) =>
    nativePost({ error: "page: " + ((e.reason && (e.reason.message || e.reason)) || "unhandled rejection") }));
  const origConsoleError = console.error.bind(console);
  console.error = (...args) => {
    origConsoleError(...args);
    try {
      nativePost({ error: "console: " + args.map((a) => (a && a.message) || String(a)).join(" ").slice(0, 300) });
    } catch {}
  };
  // Returns whether the text was a command this engine answered (panel or
  // reply) — false lets the shell send it as a normal message (bot commands).
  window.lchatNative.runCommand = (text) =>
    runCommand(text, tid, (r) =>
      nativePost({ notice: { from: (r && r.sender && r.sender.name) || "", text: (r && r.text) || "" } }));
  // Escape in the native composer (and the shell's own chrome) dismisses.
  window.lchatNative.dismissPanel = () => closeCommandPanel(tid);
  nativePost({ commandHostReady: true });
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
  // Snapshot the response BEFORE apply: decryptRosterLabels writes decrypted
  // names onto these entries, and plaintext must never reach the store.
  if (Array.isArray(r.roster)) bootRaw.roster = structuredClone(r);
  await applyRoster(r);
  scheduleStoreSnapshot();
}

// The apply half of loadRoster — also run over the cached response on boot.
async function applyRoster(r) {
  roster = r.roster || [];
  // In embed mode the shell tells us our user id up front (it can't be matched by
  // public key — the webview never holds one). Otherwise find ourselves by pubkey.
  if (!myUserId) {
    const me = roster.find((e) => e.public_key === session.userPub);
    myUserId = me ? me.user_id : "";
  }
  // The "New member" fallback (here and on every outbound payload): setup and
  // welcome claimers are signed in nameless until Eleven's first question — if
  // they send anything before answering, recipients never see a blank sender.
  setCurrentUser(myUserId, session.name || "New member"); // let apps do per-user logic (e.g. poll "your vote")
  if (instanceKey) await decryptRosterLabels();
  verifyInviteBindings(); // KT: check any invitees we hold bind keys for (#573)
}

// ---- key transparency: verify-before-wrap (advisory, #573) ----------------
// The inviter is the one member who holds T for a joiner, so only they can
// check the bind-MAC. We stash each invitee's bind key at invite time, and
// once they've joined + published a key, confirm the roster key is the one
// THEY published — not a substitute the server slipped in. Advisory by design
// (Paul's call): a mismatch records an integrity alert (raising the banner),
// never blocks a wrap. A verified binding is dropped (the key can't change —
// setUserPublicKey never overwrites it). Absence of a bind-MAC (a pre-KT
// member) is "unverified", not an alarm.
// Only 1:1 single-use invites (inviteSomeone) stash a bind key: their T is
// known to exactly the inviter + joiner, so the MAC is unforgeable. Reusable
// admin/cohort invites share T among every link holder, so their bind-MAC
// proves nothing — NEVER call rememberInviteBindKey for those.
const INVITE_BINDS_KEY = "lchat_invite_binds";
const INVITE_BINDS_MAX = 500;
let bindUnverifiedCount = 0; // invited members keyed WITHOUT a MAC (rollout / downgrade); shown in /integrity
function loadInviteBinds() {
  try {
    return JSON.parse(localStorage.getItem(INVITE_BINDS_KEY) || "{}") || {};
  } catch {
    return {};
  }
}
function rememberInviteBindKey(uid, bindKey) {
  if (!uid || !bindKey) return;
  const m = loadInviteBinds();
  m[uid] = bindKey;
  localStorage.setItem(INVITE_BINDS_KEY, JSON.stringify(m));
}
async function verifyInviteBindings() {
  const m = loadInviteBinds();
  const uids = Object.keys(m);
  if (!uids.length) return;
  let unverified = 0;
  const next = {}; // rebuilt so members who've LEFT the roster are pruned (bounded growth)
  for (const uid of uids) {
    const e = roster.find((x) => x.user_id === uid);
    if (!e) continue; // member gone (removed) — drop the stale stash
    // Keep the bind key as long as the member is present and re-verify on EVERY
    // roster load, NOT once: a compromised server can substitute the key at any
    // later wrap (a new group, a tier re-key), so a one-shot check would miss it.
    next[uid] = m[uid];
    if (!e.public_key) continue; // hasn't published a key yet — check next time
    if (!e.bind_mac) {
      // Keyed but no MAC. Benign during rollout (a pre-KT joiner), but for
      // someone WE invited post-rollout it's a possible downgrade — surface it
      // in /integrity (advisory), don't banner (rollout would be too noisy).
      unverified++;
      continue;
    }
    let ok = false;
    try {
      ok = await verifyBindMac(m[uid], e.public_key, e.bind_mac);
    } catch {
      continue;
    }
    if (!ok) {
      integrity.recordAlert("key-substitution", uid);
      renderIntegrityBanner();
    }
  }
  // Hard backstop on growth (object keeps insertion order → drop the oldest).
  const keep = Object.keys(next);
  if (keep.length > INVITE_BINDS_MAX) {
    for (const k of keep.slice(0, keep.length - INVITE_BINDS_MAX)) delete next[k];
  }
  bindUnverifiedCount = unverified;
  localStorage.setItem(INVITE_BINDS_KEY, JSON.stringify(next));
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
      if (e.avatar_alt_blob) {
        try {
          e.avatarAlt = await decrypt(instanceKey, e.avatar_alt_blob);
        } catch {}
      }
      if (e.description_blob) {
        try {
          e.about = await decrypt(instanceKey, e.description_blob);
        } catch {}
      }
    }),
  );
  backfillLegacyLabels();
}

// Seal legacy plaintext names (docs/no-plaintext.md): a person whose name
// predates label_blob still has it readable at rest until THEY next load the
// app — which an inactive member never does. We hold the instance key, so seal
// it for them; the server's gate is strictly fill-once (people only, plaintext
// still present, no existing blob), so this client only re-encodes the name
// the server already stored. (The server can't verify blob content — the
// honest-member assumption here is stated at postLabelBackfill in main.go.)
// Fire-and-forget.
const labelBackfillSent = new Set();
function backfillLegacyLabels() {
  if (!instanceKey) return;
  for (const e of roster) {
    if (e.is_agent || e.label_blob || !e.label || labelBackfillSent.has(e.user_id)) continue;
    labelBackfillSent.add(e.user_id);
    encrypt(instanceKey, e.label)
      .then((blob) =>
        fetch("/api/label/backfill", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ token: session.token, user_id: e.user_id, label_blob: blob }),
        }),
      )
      .catch(() => {});
  }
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

// Publish our "about me" text, encrypted under the instance key ("" clears it).
// The server stores only the blob and serves it to our connections, who decrypt
// it like the display name.
async function publishMyDescription(text) {
  if (!instanceKey || !myUserId) return;
  try {
    const blob = text ? await encrypt(instanceKey, text) : "";
    await fetch("/api/description", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token, description_blob: blob }),
    });
    const me = roster.find((e) => e.user_id === myUserId);
    if (me) {
      me.about = text;
      me.description_blob = blob;
    }
  } catch {}
}

// ---- per-viewer names (#577) ---------------------------------------------
// What *I* call people, independent of the name they publish: uid → { name,
// seen } (see ui.js displayNameFor/renameNotice for the two rules). The whole
// map is one blob sealed to MY OWN public key (sealForPub) — deliberately
// stricter than the instance-key blobs: my names for people are mine, not the
// group's, so other members can't open it. Devices share the keypair, so it
// syncs across my devices for free. The native embed never holds userPriv, so
// there this stays empty and published names render (native parity follows).
let nicknames = {};
// Ops this device has made that the server copy may not have yet: uid → the
// entry to write, or null for "cleared". Saves re-read the server blob and
// replay only these on top — so a stale tab never clobbers names set on
// another device, and a boot whose load failed can't turn the next save into
// a wipe of everything stored. Ops stay queued (and retry) until a save lands.
const nicknameOps = new Map();
let nickRetryTimer = 0;
// The server blob's version at our last read — sent back with each save so a
// stale write 409s (compare-and-swap) instead of racing another device.
let nicknamesVersion = 0;

// The server's current map, or null when it can't be known right now (fetch
// failed, blob won't open, no key). null means "don't write" — never guess.
async function fetchServerNicknames() {
  if (!session.userPriv) return null;
  try {
    const r = await fetch(`/api/nicknames?token=${encodeURIComponent(session.token)}`);
    if (!r.ok) return null;
    const body = await r.json();
    bootRaw.nick = { version: body.version || 0, nicknames_blob: body.nicknames_blob || "" };
    scheduleStoreSnapshot();
    return await applyNicknamesBody(body);
  } catch {
    return null;
  }
}

// Decode a /api/nicknames body (sealed to our own key) — shared with the
// cached-snapshot hydrate.
async function applyNicknamesBody(body) {
  nicknamesVersion = body.version || 0;
  if (!body.nicknames_blob) return {};
  const obj = await openSealed(body.nicknames_blob, session.userPriv);
  return (obj && obj.names) || {};
}

async function loadNicknames() {
  const server = await fetchServerNicknames();
  if (server) nicknames = server;
}

// Read-modify-write: re-read the server copy and replay only this device's
// pending ops on top, then seal + store. Returns false — leaving the ops
// queued and a retry scheduled — when the read or the write fails. Saves are
// serialized on a chain: two quick renames must not interleave their
// fetch/POST pairs (the second's op would be dropped by the first's cleanup).
let nickSaveChain = Promise.resolve(true);
function saveNicknames() {
  nickSaveChain = nickSaveChain.then(saveNicknamesNow, saveNicknamesNow);
  return nickSaveChain;
}

async function saveNicknamesNow() {
  if (!session.userPriv || !session.userPub) return true;
  if (!nicknameOps.size) return true;
  const included = [...nicknameOps.entries()];
  const base = await fetchServerNicknames();
  if (!base) return queueNickRetry();
  const baseVersion = nicknamesVersion; // pin the version this merge is built on
  const merged = { ...base };
  for (const [uid, entry] of included) {
    if (entry) merged[uid] = entry;
    else delete merged[uid];
  }
  try {
    const blob = await sealForPub(session.userPub, { v: 1, names: merged });
    const r = await fetch("/api/nicknames", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token, nicknames_blob: blob, version: baseVersion }),
    });
    // A 409 means another device wrote between our read and this write — the
    // queued ops retry over a fresh read (read-modify-write converges).
    if (!r.ok) return queueNickRetry();
    nicknamesVersion = ((await r.json()) || {}).version || baseVersion + 1;
    nicknames = merged; // adopt anything another device stored meanwhile too
    // Clear only what this save wrote — an op re-set mid-save stays queued.
    for (const [uid, entry] of included) if (nicknameOps.get(uid) === entry) nicknameOps.delete(uid);
    return true;
  } catch {
    return queueNickRetry();
  }
}

// A failed save must not be a silent loss: keep trying while ops are queued.
// Always returns false so saveNicknames' failure paths read as one-liners.
function queueNickRetry() {
  clearTimeout(nickRetryTimer);
  nickRetryTimer = setTimeout(async () => {
    if (nicknameOps.size && (await saveNicknames())) await refreshNamesUI();
  }, 5000);
  return false;
}

// Set (or with "" clear) my name for someone, stamping `seen` with their
// current published label so a later rename of theirs prompts me exactly once.
// Returns whether the save has landed (false = applied locally, still syncing).
async function setNickname(uid, name) {
  const e = roster.find((x) => x.user_id === uid);
  const entry = name ? { name, seen: (e && e.label) || "" } : null;
  if (entry) nicknames[uid] = entry;
  else delete nicknames[uid];
  nicknameOps.set(uid, entry);
  const ok = await saveNicknames();
  await refreshNamesUI();
  return ok;
}

// Acknowledge a rename: keep my name but stop prompting (keep=true), or drop
// my name and follow theirs from now on (keep=false).
async function resolveRename(uid, keep) {
  const e = roster.find((x) => x.user_id === uid);
  const nick = nicknames[uid];
  if (!nick) return true;
  const entry = keep ? { name: nick.name, seen: (e && e.label) || nick.seen } : null;
  if (entry) nicknames[uid] = entry;
  else delete nicknames[uid];
  nicknameOps.set(uid, entry);
  const ok = await saveNicknames();
  await refreshNamesUI();
  return ok;
}

// ---- Muted people (issue #578) ----------------------------------------------
// Who I've muted, as a private set synced across my devices via the sealed
// prefs blob (/api/prefs) — the same seal-to-my-own-key + compare-and-swap
// shape as nicknames. Fully client-side: a muted person's messages fold to a
// quiet stub and never notify, but nothing changes for them and the server
// never learns who's muted.
let mutedPeople = new Set();
const mutedOps = new Map(); // uid -> true (mute) | false (unmute), pending sync
let mutedRetryTimer = 0;
let prefsVersion = 0;

async function fetchServerPrefs() {
  if (!session.userPriv) return null;
  try {
    const r = await fetch(`/api/prefs?token=${encodeURIComponent(session.token)}`);
    if (!r.ok) return null;
    const body = await r.json();
    prefsVersion = body.version || 0;
    if (!body.prefs_blob) return {};
    const obj = await openSealed(body.prefs_blob, session.userPriv);
    return obj || {};
  } catch {
    return null;
  }
}

async function loadModPrefs() {
  const server = await fetchServerPrefs();
  if (server) mutedPeople = new Set(server.mutedPeople || []);
}

// Read-modify-write with the same serialized chain + retry the nicknames blob
// uses: replay only this device's pending ops over a fresh server read.
let prefsSaveChain = Promise.resolve(true);
function saveModPrefs() {
  prefsSaveChain = prefsSaveChain.then(saveModPrefsNow, saveModPrefsNow);
  return prefsSaveChain;
}

async function saveModPrefsNow() {
  if (!session.userPriv || !session.userPub) return true;
  if (!mutedOps.size) return true;
  const included = [...mutedOps.entries()];
  const base = await fetchServerPrefs();
  if (!base) return queuePrefsRetry();
  const baseVersion = prefsVersion;
  const merged = new Set(base.mutedPeople || []);
  for (const [uid, on] of included) {
    if (on) merged.add(uid);
    else merged.delete(uid);
  }
  try {
    const blob = await sealForPub(session.userPub, { v: 1, mutedPeople: [...merged] });
    const r = await fetch("/api/prefs", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token, prefs_blob: blob, version: baseVersion }),
    });
    if (!r.ok) return queuePrefsRetry();
    prefsVersion = ((await r.json()) || {}).version || baseVersion + 1;
    mutedPeople = merged; // adopt another device's writes too
    for (const [uid, on] of included) if (mutedOps.get(uid) === on) mutedOps.delete(uid);
    return true;
  } catch {
    return queuePrefsRetry();
  }
}

function queuePrefsRetry() {
  clearTimeout(mutedRetryTimer);
  mutedRetryTimer = setTimeout(() => {
    if (mutedOps.size) saveModPrefs();
  }, 5000);
  return false;
}

// Mute or unmute a person, applying locally at once (the sync is eventual).
function setPersonMuted(uid, on) {
  if (!uid || uid === myUserId) return;
  if (on) mutedPeople.add(uid);
  else mutedPeople.delete(uid);
  mutedOps.set(uid, on);
  saveModPrefs();
  syncThreadKeysToSW(); // keep the SW's muted-people set current
  renderActiveSurfaces(); // fold/unfold their bubbles in the open thread
}

// ---- Report to admins (issue #578) ------------------------------------------
// The report sheet: category + optional words + the quoted message, sealed by
// THIS client to each admin's public key and posted as opaque blobs. The
// server keeps only queue metadata (who reported whom, where) — it cannot
// read a report, and the sheet says plainly that admins will.
function openReportSheet({ uid, threadId, message }) {
  const e = roster.find((x) => x.user_id === uid);
  if (!e) return;
  const who = displayNameFor(nicknames[uid], e.label) || "this member";
  const backdrop = modal();
  const card = backdrop.querySelector(".sheet");
  const h = document.createElement("h2");
  h.textContent = `Report ${who}`;
  card.appendChild(h);

  // Category — the familiar triad, as radio chips.
  const catWrap = document.createElement("div");
  catWrap.className = "report-cats";
  catWrap.setAttribute("role", "radiogroup");
  catWrap.setAttribute("aria-label", "Reason");
  let category = "";
  const cats = [
    ["spam", "Spam"],
    ["harassment", "Harassment"],
    ["other", "Something else"],
  ];
  for (const [val, label] of cats) {
    const b = document.createElement("button");
    b.type = "button";
    b.className = "report-cat";
    b.textContent = label;
    b.setAttribute("role", "radio");
    b.setAttribute("aria-checked", "false");
    b.onclick = () => {
      category = val;
      for (const x of catWrap.children) {
        x.classList.toggle("on", x === b);
        x.setAttribute("aria-checked", x === b ? "true" : "false");
      }
      send.disabled = false;
    };
    catWrap.appendChild(b);
  }
  card.appendChild(catWrap);

  // The quoted evidence — shown so the reporter knows exactly what travels.
  if (message && (message.text || (message.attachments || []).length)) {
    const q = document.createElement("blockquote");
    q.className = "report-quote";
    const qwho = document.createElement("strong");
    qwho.textContent = who + ": ";
    q.appendChild(qwho);
    q.appendChild(
      document.createTextNode(message.text || (message.attachments || []).map((a) => a.name || "attachment").join(", ")),
    );
    card.appendChild(q);
  }

  const ta = document.createElement("textarea");
  ta.rows = 3;
  ta.maxLength = 1000;
  ta.placeholder = "Anything the admins should know (optional)";
  card.appendChild(ta);

  // Honest copy — testimony, not proof; admins see what you send.
  const note = document.createElement("div");
  note.className = "field-note";
  note.textContent =
    "Your report goes to this space's admins, including the message above and what you write. Reports can't be verified automatically — admins read them and use their judgment.";
  card.appendChild(note);

  // One tap to also stop seeing them.
  const muteRow = document.createElement("label");
  muteRow.className = "report-mute-row";
  const muteCb = document.createElement("input");
  muteCb.type = "checkbox";
  muteRow.appendChild(muteCb);
  muteRow.appendChild(document.createTextNode(` Also mute ${who}`));
  if (!mutedPeople.has(uid)) card.appendChild(muteRow);
  const blockRow2 = document.createElement("label");
  blockRow2.className = "report-mute-row";
  const blockCb = document.createElement("input");
  blockCb.type = "checkbox";
  blockRow2.appendChild(blockCb);
  blockRow2.appendChild(document.createTextNode(` Also block ${who} (mutes, ends your DM, stops new contact)`));
  if (!blockedPeople.has(uid)) card.appendChild(blockRow2);

  const foot = document.createElement("div");
  foot.className = "row";
  foot.style.cssText = "justify-content:flex-end;gap:8px;margin-top:14px";
  const cancel = document.createElement("button");
  cancel.className = "secondary";
  cancel.textContent = "Cancel";
  cancel.onclick = () => backdrop.remove();
  const send = document.createElement("button");
  send.textContent = "Send report";
  send.disabled = true; // until a category is picked
  send.onclick = async () => {
    // Sealing to every admin key + the POST takes a beat — freeze the whole
    // form and spin on the button so the pause reads as work, not a hang.
    const controls = [send, cancel, ta, muteCb, blockCb, ...catWrap.querySelectorAll("button")];
    const freeze = (on) => {
      for (const c of controls) c.disabled = on;
    };
    freeze(true);
    send.textContent = "";
    const spin = document.createElement("span");
    spin.className = "btn-spinner";
    spin.setAttribute("aria-hidden", "true");
    send.append(spin, document.createTextNode(" Sending…"));
    send.setAttribute("aria-busy", "true");
    const unfreeze = (label) => {
      freeze(false);
      send.removeAttribute("aria-busy");
      send.textContent = label;
    };
    try {
      const admins = roster.filter((x) => x.role === "admin" && x.public_key && !x.is_agent);
      if (!admins.length) throw new Error("no admins");
      const content = {
        v: 1,
        category,
        text: ta.value.trim(),
        reported: { uid, name: e.label || "" },
        threadName: threadId ? threadName[threadId] || "" : "",
      };
      if (message) {
        content.evidence = [
          {
            sid: message.sid || 0,
            uid: message.uid || "",
            name: message.name || "",
            ts: message.ts || 0,
            text: message.text || "",
            attachments: (message.attachments || []).map((a) => a.name || a.type || "attachment"),
          },
        ];
      }
      const blobs = [];
      for (const a of admins) {
        blobs.push({ admin_id: a.user_id, blob: await sealForPub(a.public_key, content) });
      }
      const r = await fetch("/api/reports", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: session.token, reported_id: uid, thread_id: threadId || "", blobs }),
      });
      if (r.status === 429) {
        unfreeze("Too many reports just now — try later");
        send.disabled = true; // the brake decides when, not another click
        return;
      }
      if (!r.ok) throw new Error("server");
      if (blockCb.checked) await setPersonBlocked(uid, true);
      else if (muteCb.checked) setPersonMuted(uid, true);
      // Success replaces the WHOLE sheet — a frozen form with its buttons
      // gone reads as broken, not done. role=status so AT announces it.
      card.textContent = "";
      const done = document.createElement("div");
      done.className = "report-done";
      done.setAttribute("role", "status");
      done.textContent = "✓ Report sent — the admins will take it from here.";
      card.appendChild(done);
      setTimeout(() => backdrop.remove(), 1400);
    } catch {
      unfreeze("Couldn't send — try again");
    }
  };
  foot.appendChild(cancel);
  foot.appendChild(send);
  card.appendChild(foot);
}

// ---- Blocked people (issue #578) ---------------------------------------------
// Who I've blocked. The record lives server-side (it's what ENFORCES no new
// contact — DMs, group adds, pushes); blocking also mutes client-side so their
// existing messages fold away. They're never told.
let blockedPeople = new Set();

async function loadBlocks() {
  try {
    const r = await fetch(`/api/blocks?token=${encodeURIComponent(session.token)}`);
    if (!r.ok) return;
    const body = await r.json();
    blockedPeople = new Set(body.blocked || []);
  } catch {}
}

async function setPersonBlocked(uid, on) {
  if (!uid || uid === myUserId) return false;
  try {
    const r = on
      ? await fetch("/api/blocks", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ token: session.token, user_id: uid }),
        })
      : await fetch(`/api/blocks/${encodeURIComponent(uid)}`, {
          method: "DELETE",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ token: session.token }),
        });
    if (!r.ok) return false;
  } catch {
    return false;
  }
  if (on) {
    blockedPeople.add(uid);
    setPersonMuted(uid, true); // block implies you stop seeing them
    const dm = existingDM(uid);
    if (dm) {
      dmClosed[dm.id] = true; // the server just closed it; mirror at once
      hidden[dm.id] = true;
    }
  } else {
    blockedPeople.delete(uid); // the mute stays until they unmute — a separate choice
  }
  renderThreadList();
  renderActiveSurfaces();
  return true;
}

function rosterLabel(userId) {
  const e = roster.find((x) => x.user_id === userId);
  return displayNameFor(nicknames[userId], e && e.label) || "Someone";
}

// The published label only — for anything that leaves this device inside a
// shared payload (membership announce texts, invite pre-fills): my private
// names for people must never ride where other members can read them.
function publishedLabel(userId) {
  const e = roster.find((x) => x.user_id === userId);
  return e && e.label ? e.label : "Someone";
}

// Does a roster entry match a (lowercased) search query? Both names count:
// what pickers display is my name for them, so searching the name you can see
// must find them — and searching their published name must too.
function rosterMatches(e, q) {
  if ((e.label || "").toLowerCase().includes(q)) return true;
  const nick = nicknames[e.user_id];
  return !!nick && !!nick.name && nick.name.toLowerCase().includes(q);
}

// Presence ("online" | "away" | "offline" | "") rides on roster entries: seeded
// by /api/roster, kept live by "presence" WS frames. "" = unknown (no dot).
function rosterPresence(userId) {
  const e = roster.find((x) => x.user_id === userId);
  return (e && e.presence) || "";
}

// Fill `el` with a status line — a coloured dot (green/yellow/red) + the
// Online/Away/Offline text, on an inline-flex wrapper so the dot centres
// against the text. Empties the element when the state is unknown.
function setPresenceLine(el, presence) {
  el.textContent = "";
  const label = presenceLabel(presence);
  if (!label) return;
  const line = document.createElement("span");
  line.className = "presence-line";
  const dot = document.createElement("span");
  dot.className = "p-dot " + presence;
  dot.setAttribute("aria-hidden", "true");
  line.appendChild(dot);
  line.appendChild(document.createTextNode(label));
  el.appendChild(line);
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
// one-line description (the Helpers catalog blurb — the "what am I adding?"
// hint), or for a person their own "about me" line (decrypted from the roster).
function pickerName(e) {
  const nm = document.createElement("span");
  // Name + badge on a centered flex line; the description (if any) sits below.
  const line = document.createElement("span");
  line.style.cssText = "display:flex;align-items:center;";
  const txt = document.createElement("span");
  txt.textContent = displayNameFor(nicknames[e.user_id], e.label);
  line.appendChild(txt);
  if (e.is_agent) line.appendChild(agentTag(false, e.kind));
  nm.appendChild(line);
  const blurb = e.is_agent ? e.description : e.about;
  if (blurb) {
    const d = document.createElement("span");
    d.className = "helper-desc";
    d.textContent = blurb;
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
// Holder liveness from the last keyless /api/instance-key read (#785): are
// any key holders online, and when was one last around. Feeds the honest
// invite copy below; null until a keyless read reports it.
let keyHolderState = null;

async function setupInstanceKey() {
  let r;
  try {
    r = await (await fetch(`/api/instance-key?token=${encodeURIComponent(session.token)}`)).json();
  } catch {
    return;
  }
  if ("holders_online" in r) keyHolderState = { online: !!r.holders_online, lastActive: r.holders_last_active || 0 };
  if (r.wrapped) {
    bootRaw.instance = { wrapped: r.wrapped };
    scheduleStoreSnapshot();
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
    // It exists but we don't hold a copy yet. Nudge any online holder to wrap it
    // to us, then poll to pick up the grant — and KEEP re-nudging (on focus, and
    // on a slow timer) until it lands: the first holder to see a nudge may come
    // online long after the first poll would have expired, and a keyless member
    // renders everyone as "Someone" until this succeeds.
    const nudge = () => {
      fetch(`/api/instance-key/nudge?token=${encodeURIComponent(session.token)}`, { method: "POST" }).catch(() => {});
      pollForInstanceKey(4);
    };
    const onFocus = () => (instanceKey ? stopRetry() : nudge());
    const timer = setInterval(() => (instanceKey ? stopRetry() : nudge()), 60000);
    const stopRetry = () => {
      clearInterval(timer);
      removeEventListener("focus", onFocus);
    };
    addEventListener("focus", onFocus);
    fetch(`/api/instance-key/nudge?token=${encodeURIComponent(session.token)}`, { method: "POST" }).catch(() => {});
    pollForInstanceKey(24);
  }
}

// After nudging holders, poll for a wrapped instance key; once granted, unwrap it
// and re-render avatars. (The open Edit-profile sheet picks it up on next open.)
async function pollForInstanceKey(tries = 24) {
  for (let i = 0; i < tries && !instanceKey; i++) {
    await new Promise((res) => setTimeout(res, 2500));
    if (instanceKey) return;
    let r;
    try {
      r = await (await fetch(`/api/instance-key?token=${encodeURIComponent(session.token)}`)).json();
    } catch {
      continue;
    }
    if ("holders_online" in r) keyHolderState = { online: !!r.holders_online, lastActive: r.holders_last_active || 0 };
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

// Fetch the access levels and unwrap our tier keys (each an instance-key-style
// wrapped blob). A level we belong to but hold no key for yet gets a targeted
// nudge — the server prods current holders, one of whom wraps it to us.
async function loadTiers() {
  let rows;
  try {
    rows = (await (await fetch(`/api/tiers?token=${encodeURIComponent(session.token)}`)).json()).tiers || [];
  } catch {
    return; // offline — the next boot or WS prod retries
  }
  bootRaw.tiers = structuredClone(rows);
  scheduleStoreSnapshot();
  await applyTiers(rows, true);
}

// The apply half of loadTiers. `live` gates the nudge/grant side-effects —
// a cached-snapshot hydrate only unwraps keys; the real fetch that follows
// does the network housekeeping.
async function applyTiers(rows, live) {
  tiers = rows;
  for (const t of tiers) {
    if (!tierKeys[t.id] && t.wrapped) {
      try {
        const b64 = await unwrapThreadKey(t.wrapped, session.userPriv);
        tierKeys[t.id] = await importKey(b64);
        tierKeyB64[t.id] = b64;
      } catch (e) {
        console.error("unwrap tier", t.id, e);
      }
    }
    if (!live) continue;
    if (t.mine && !t.wrapped && (t.have || []).length) {
      fetch(`/api/tiers/${encodeURIComponent(t.id)}/nudge`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: session.token }),
      }).catch(() => {});
    }
    // Holder-side self-healing (grantInstanceKeyTo's rule, per level): wrap
    // our copy to any member still missing theirs — no nudge needed, so key
    // delivery survives the one-shot prod being missed.
    if (tierKeyB64[t.id]) {
      const have = new Set(t.have || []);
      const grants = [];
      for (const uid of (t.members || []).filter((u) => !have.has(u))) {
        const e = roster.find((x) => x.user_id === uid && x.public_key);
        if (e) grants.push({ user_id: uid, wrapped: await wrapThreadKey(tierKeyB64[t.id], e.public_key) });
      }
      if (grants.length) {
        fetch(`/api/tiers/${encodeURIComponent(t.id)}/keys`, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ token: session.token, grants }),
        }).catch(() => {});
      }
    }
  }
}

// Access levels re-sync on focus (throttled): the instance key polls on a
// timer; levels get the cheaper version — returning to the tab retries key
// delivery both ways (our nudge, our holder backfill).
let tiersFocusSyncAt = 0;
window.addEventListener("focus", () => {
  if (!session || Date.now() - tiersFocusSyncAt < 60000) return;
  tiersFocusSyncAt = Date.now();
  loadTiers();
});

// A member's own show/hide for a level (honoured only under the "user"
// policy). Used by the self-view in Edit profile; returns true on success.
async function setTierShown(id, show) {
  try {
    const r = await fetch(`/api/tiers/${encodeURIComponent(id)}/show`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token, show }),
    });
    return r.ok;
  } catch {
    return false;
  }
}

// ---- paid access levels: member billing calls (subscriptions.go) ----------
// Each returns {url} for a redirect, true for a plain ok, or null on failure.
async function billingPost(path, body) {
  try {
    const r = await fetch(path, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token, ...body }),
    });
    if (!r.ok) return null;
    return await r.json().catch(() => ({}));
  } catch {
    return null;
  }
}
const subscribeToLevel = (id) => billingPost(`/api/tiers/${encodeURIComponent(id)}/subscribe`, {});
const cancelLevelSub = (id) => billingPost(`/api/tiers/${encodeURIComponent(id)}/cancel-subscription`, {});
// Resume un-cancels the EXISTING subscription (clears cancel-at-period-end) —
// never a fresh checkout, which would open a second, double-charging sub.
const resumeLevelSub = (id) => billingPost(`/api/tiers/${encodeURIComponent(id)}/resume`, {});
const changeLevelSub = (fromId, toId) => billingPost(`/api/tiers/${encodeURIComponent(fromId)}/change`, { to_tier: toId });
const levelPortal = (id) => billingPost(`/api/tiers/${encodeURIComponent(id)}/portal`, {});

// A calm, dated day like "5 February 2026" from unix seconds.
function billingDate(unixSecs) {
  if (!unixSecs) return "";
  try {
    return new Date(unixSecs * 1000).toLocaleDateString(undefined, { day: "numeric", month: "long", year: "numeric" });
  } catch {
    return "";
  }
}

// A level's price as "€5 / month" (symbol-lite: uses the currency code when we
// don't know the symbol — clearer than guessing).
function levelPrice(t) {
  if (!t.price_cents) return "";
  const amount = (t.price_cents / 100).toFixed(t.price_cents % 100 ? 2 : 0);
  const sym = { usd: "$", eur: "€", gbp: "£" }[(t.currency || "").toLowerCase()] || (t.currency || "").toUpperCase() + " ";
  const per = t.interval === "year" ? "year" : "month";
  return { text: `${sym}${amount}`, per };
}

// Make sure every member of a level holds its key, as far as THIS client can:
// wrap with our copy if we hold one, or mint if nobody holds one yet (the mint
// moment — the server allows it for admins only). A minting admin who isn't a
// member of the level DISCARDS the raw key after wrapping: curating a level
// must not silently grant the curator read access to what it will gate.
async function ensureTierKeys(id) {
  await loadTiers();
  const level = tiers.find((t) => t.id === id);
  if (!level) return;
  const have = new Set(level.have || []);
  const need = (level.members || []).filter((uid) => !have.has(uid));
  if (!need.length) return;
  let b64 = tierKeyB64[id];
  let minting = false;
  if (!b64) {
    if (have.size) return; // holders exist — the server's prod asks them instead
    minting = true;
    b64 = (await generateKey()).b64;
  }
  const grants = [];
  for (const uid of need) {
    const e = roster.find((x) => x.user_id === uid && x.public_key);
    if (e) grants.push({ user_id: uid, wrapped: await wrapThreadKey(b64, e.public_key) });
  }
  if (!grants.length) return; // a key that reached nobody must not be installed
  const r = await fetch(`/api/tiers/${encodeURIComponent(id)}/keys`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ token: session.token, grants }),
  });
  if (!r.ok) {
    // Lost a mint race (409), the level's key is gone (410), or auth/server
    // trouble — NEVER install a key the server rejected: a locally-kept
    // loser key would gate groups nobody else can open. Reload and let the
    // holder/nudge machinery take over from the server's truth.
    await loadTiers();
    return;
  }
  if (minting && (level.members || []).includes(myUserId)) {
    tierKeyB64[id] = b64;
    tierKeys[id] = await importKey(b64);
  }
  // minting && not a member → b64 goes out of scope right here, on purpose.
}

// Flip the open Edit-profile sheet's photo control from "Photo syncing…" to
// "Change photo" the moment the instance key arrives (live, no reload needed).
function refreshProfilePhotoBtn() {
  const b = document.getElementById("me-photo-btn");
  if (b && instanceKey) {
    b.disabled = false;
    b.textContent = "Change photo";
  }
  // The "About you" field in the same sheet waits on the key too.
  const a = document.getElementById("me-about");
  if (a && instanceKey && a.disabled) {
    a.disabled = false;
    a.placeholder = "A line or two about yourself";
    const e = roster.find((x) => x.user_id === myUserId);
    if (!a.value) a.value = (e && e.about) || "";
  }
}

// Wrap the instance key to every roster member not already in `have`.
async function grantInstanceKeyTo(have) {
  if (!instanceKeyB64) return;
  const haveSet = new Set(have);
  const grants = [];
  for (const e of roster) {
    // Skip keyless members — a pending invitee who hasn't joined yet has no
    // public key to wrap to (connections() returns them for pending-DM names).
    // Without this guard wrapThreadKey's importKey throws DataError and aborts
    // boot for *everyone*; they pick up the key from a holder's backfill once
    // they join and publish one.
    if (e.public_key && !haveSet.has(e.user_id)) {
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
  // The live agent Eleven is the UPGRADED built-in helper, not a stranger:
  // until someone gives it a custom photo it wears the app icon — the same
  // face as the scripted welcome/setup conversations (one Eleven).
  if (e && e.is_agent && !e.avatar && /^eleven$/i.test(e.label || "")) return "/static/icon-192.png";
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
  if (Array.isArray(r.threads) && !embed) {
    // Snapshot before apply mutates entries (e.g. the open_key "set" gate fix).
    bootRaw.threads = structuredClone(r);
    scheduleStoreSnapshot();
    // Threads we've left / been removed from must not keep readable local rows
    // beyond what this device's keys already imply — prune the store to the
    // live list (an error body never reaches here, so it can't wipe the cache).
    storeCachedThreadIds()
      .then((ids) => Promise.all(staleThreadIds(ids, r).map((id) => storeClearThread(id))))
      .catch(() => {});
  }
  await applyThreads(r);
}

// The apply half of loadThreads (unwrap keys → titles → previews → dots) —
// also run over the cached response on boot, so hydration and the network
// path are one code path.
async function applyThreads(r) {
  threads = r.threads || [];
  for (const t of threads) {
    if (!threadKeys[t.id] && (t.wrapped || t.open_key)) {
      // Two key sources: the per-member wrapped copy, then — for open groups —
      // open_key (the thread key encrypted under the instance key). open_key is
      // a true fallback, not an else: a bad wrapped blob must not hide an open
      // group the instance key can decrypt. If the instance key hasn't arrived
      // yet, skip for now; boot / onInstanceKeyReady re-fold the list.
      let b64 = null;
      if (t.wrapped) {
        try {
          b64 = await unwrapThreadKey(t.wrapped, session.userPriv);
        } catch (e) {
          console.error("unwrap thread", t.id, e);
        }
      }
      if (!b64 && t.open_key) {
        // The open_key's wrapping key depends on the gate: a level-gated
        // group's rides under that tier's key, an ungated one under the
        // instance key. Either may not have arrived yet — boot and the
        // key-granted prods re-fold when it does.
        const src = t.open_tier ? tierKeys[t.open_tier] : instanceKey;
        if (src) {
          try {
            b64 = (await decrypt(src, t.open_key)).k;
          } catch (e) {
            console.error("unwrap open thread", t.id, e);
          }
        }
      }
      if (!b64) continue;
      threadKeys[t.id] = await importKey(b64);
      threadKeyB64[t.id] = b64;
    }
    threadName[t.id] = await displayName(t);
    hidden[t.id] = !!t.hidden; // closed chats (server-synced) are dropped from the list
    pinned[t.id] = !!t.pinned; // pinned chats (server-synced) float to the top
    muted[t.id] = !!t.muted; // muted chats (server-synced) stay quiet
    dmClosed[t.id] = !!t.dm_closed; // ended DMs show the closed banner, not a composer
    // The server's watermark can trail a POST we just made — never regress ours.
    readMarks[t.id] = Math.max(readMarks[t.id] || 0, t.last_read_at || 0);
    if (t.last_blob && threadKeys[t.id]) {
      try {
        const payload = takeGossip(await decrypt(threadKeys[t.id], t.last_blob), false);
        // A typed app event (e.g. vault.add) has no .text — previewText would
        // read it as an empty chat message and render "Name: " with nothing
        // after the colon. Route it through the OWNING APP's preview hook
        // instead (same as the live path below), leaving the row's stale
        // preview in place when the app declares none (silent, not blank).
        if (isAppType(payload.type)) {
          const pv = appPreview(payload);
          if (pv) threadPreview[t.id] = pv;
        } else if (payload.type !== "reaction") {
          // A trailing reaction event stays silent (like the live path) —
          // previewText would render it as "Name: " with nothing after.
          previewPayload[t.id] = payload;
          threadPreview[t.id] = previewText(t, payload);
        }
        // Seed the unread dot from the synced watermark, applying the same
        // gates as a live frame: your own last message never lights it (you
        // sent it, or replying elsewhere means you read it), and app events
        // only light it if the app says so. A silent app event neither lights
        // nor clears — an earlier lit dot stays lit, matching the live path.
        if (t.id !== activeId) {
          if ((t.last_at || 0) <= readMarks[t.id] || ownMessage(payload, myUserId, session.name)) {
            unread[t.id] = false;
          } else if (payload.type === "reaction") {
            // Someone reacting never lights the dot (matching the live path);
            // an earlier lit dot stays lit.
          } else if (!isAppType(payload.type) || appUnread(payload)) {
            unread[t.id] = true;
          }
        }
      } catch {}
    }
  }
  syncThreadKeysToSW();
}

// Advance this user's read watermark for a thread to its newest message — the
// server relays it to their other devices so the dot clears everywhere, and
// remembers it so a reload doesn't resurrect it. Local-first and deduped: the
// mark moves before the POST, and an already-current mark makes this a no-op
// (so calling it on every live message while a thread is open stays cheap).
function markThreadRead(id) {
  const t = threads.find((x) => x.id === id);
  const at = (t && t.last_at) || 0;
  if (!at || at <= (readMarks[id] || 0)) return;
  readMarks[id] = at;
  fetch(`/api/threads/${encodeURIComponent(id)}/read`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ token: session.token, last_read_at: at }),
  }).catch(() => {});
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
  // The SW also needs to know who "me" is: reaction pushes are shown only to
  // the reacted-to message's author (see sw.js), decided after decryption.
  if (myUserId) idbSet("myUid", myUserId).catch(() => {});
  // Names for the SW's notification text (#577): a sender resolves by uid to
  // the name I show for them, and @mentions in the body rewrite to my names.
  // Pre-resolved here (the SW holds no keys for the nicknames blob) — kept
  // fresh by refreshNamesUI, which calls this on every name change.
  const byUid = {};
  for (const e of roster) {
    const n = displayNameFor(nicknames[e.user_id], e.label);
    if (n) byUid[e.user_id] = n;
  }
  idbSet("memberNames", { byUid, renames: nicknameRenames() }).catch(() => {});
  // Mute state for the SW's own notification gate. The server already skips
  // pushes for muted THREADS; muted PEOPLE are invisible to it by design, so
  // the sender check after decryption is the only place that one can run.
  const mutedThreads = Object.keys(muted).filter((id) => muted[id]);
  idbSet("muted", { threads: mutedThreads, people: [...mutedPeople] }).catch(() => {});
}

// The frontend build this page loaded with (server-injected into the HTML).
const APP_VERSION = (document.querySelector('meta[name="app-version"]') || {}).content || "";

// Whether ordinary members may invite people (server-injected admin setting). Gates
// the invite UI only; the server enforces it regardless.
const USER_INVITES = ((document.querySelector('meta[name="user-invites"]') || {}).content || "") === "1";

// Per-instance feature gates (server-injected admin settings). Default ON — a
// missing meta (an older server) reads as enabled — and, like USER_INVITES,
// they only hide entry points; the server enforces each gate. ENABLE_AI has no
// web entry point to hide (the sidecar enforces it), but rides along so copy
// can consult it.
const gateMeta = (name) => ((document.querySelector(`meta[name="${name}"]`) || {}).content || "") !== "0";
const ENABLE_AI = gateMeta("enable-ai");
const ENABLE_BOTS = gateMeta("enable-bots");
const ENABLE_APPS = gateMeta("enable-apps");

// Whether THIS member may invite: the toggle governs ordinary members, but an
// admin always can — otherwise the person who just set the space up couldn't
// bring anyone in without a trip to the admin console (a path we're
// sunsetting). Live read, so it's correct once the roster (which carries our
// role) has loaded.
function inviteAllowed() {
  if (USER_INVITES) return true;
  const me = roster.find((e) => e.user_id === myUserId);
  return !!(me && me.role === "admin");
}

// Whether THIS member holds the admin role — gates the Admin app's entry
// points in the pickers. A UI nicety, not security: the Admin app re-checks
// the role through its host bridge (/api/me) before doing anything.
function isAdmin() {
  const me = roster.find((e) => e.user_id === myUserId);
  return !!(me && me.role === "admin");
}

// True when a composer holds unsent text — reload paths check this so picking up
// an update never eats someone's draft. Covers every mounted chat-app composer
// (Split view shows two) plus the legacy #text box.
function hasUnsentDraft() {
  // The chat composer(s) live behind the composer.js facade — Split view can
  // mount two, and the rich backend isn't a textarea. Same semantics as the
  // old DOM query: only MOUNTED composers block (parked panes never did).
  if (anyComposerHasText()) return true;
  // The retired classic feed's #text input, until its deletion.
  const t = document.getElementById("text");
  return !!(t && t.value && t.value.trim());
}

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
      if (v && v !== APP_VERSION && !hasUnsentDraft()) location.reload();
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
  clearNotifications();
  // Returning to the app (tab/window visible again) → check for a newer build,
  // and catch up on any messages missed while hidden. This is what fixes a tapped
  // notification landing on a stale thread: the socket may still look OPEN (the OS
  // froze it without firing onclose), so a reconnect never fires — but refocus
  // always does, and re-fetches the missed messages.
  document.addEventListener("visibilitychange", () => {
    if (document.visibilityState === "visible") {
      checkForUpdate();
      resyncActive(); // its tail marks the active thread read once caught up
      focusChatComposer();
      clearNotifications();
    }
  });
  // ...and when the window itself regains focus (clicking back into the app from
  // another window/app, where the tab stayed "visible" so the handler above
  // doesn't fire). Both routes drop the caret into the composer so you're ready
  // to type — the Mac app does the same on didBecomeActive.
  window.addEventListener("focus", () => {
    focusChatComposer();
    onSawActiveThread();
  });
}

// Coming back to the app with a thread open means you've now seen whatever
// arrived in it while you were away — advance its synced read watermark
// (messages landing in the ACTIVE thread never set the local dot, so without
// this the user's other devices would keep showing one).
function onSawActiveThread() {
  if (activeId) markThreadRead(activeId);
}

// Being in the app means you've seen what the banners were shouting about: close
// any lchat notifications still sitting in the shade. Same sweep a notification
// tap does in sw.js — the shared "lchat-message" tag means there's at most one,
// covering whichever thread pushed last, so closing all loses nothing.
function clearNotifications() {
  if (!("serviceWorker" in navigator)) return;
  navigator.serviceWorker.getRegistration().then(async (reg) => {
    if (!reg) return;
    for (const n of await reg.getNotifications()) n.close();
  }).catch(() => {});
}

// Drop the caret into the live chat composer (the id-less chat.js <textarea>
// inside .chatapp-root) when the app regains focus. Desktop/Mac only: on touch,
// refocusing would pop the on-screen keyboard up on every foreground. Scoped by
// selector rather than a stashed reference so it always targets the currently
// connected root (survives the instant-restore path, which re-attaches a parked
// root without rebuilding). Exposed as a global so the Mac shell can call it too
// — it runs the full web UI, not the embed-only window.lchatNative bridge.
function focusChatComposer() {
  if (isCoarse) return;
  const ta = document.querySelector(".chatapp-root .composer .composer-input");
  if (!ta || ta === document.activeElement) return;
  // Don't yank the caret out of another field the user left mid-edit (search,
  // an inline rename, …) — only auto-focus when nothing editable holds focus.
  const active = document.activeElement;
  if (
    active &&
    active !== document.body &&
    (active.tagName === "INPUT" || active.tagName === "TEXTAREA" || active.isContentEditable)
  )
    return;
  ta.focus();
}
window.lchatFocusComposer = focusChatComposer;

// ⌘K palette bridge (Mac app). The native command palette asks the web layer
// what it can offer — the chats on this server plus the actions available to
// this member — and calls back with a pick. Labels and behaviour live HERE
// (one source of truth, like the native-menu bridge); native only draws rows.
// Returns null until the app has booted, so a join/onboarding page offers
// nothing. Kept as data-out + id-back so no web internals leak across.
window.lchatPaletteItems = () => {
  if (!myUserId) return null;
  // Same set + order as the sidebar: closed chats dropped, pinned first, then
  // most-recent-first — so the palette's top hits mirror the list you know.
  const recencyOf = (t) => t.last_at || t.created_at || 0;
  const shown = pinnedFirst(
    threads.filter((t) => !hidden[t.id]),
    (t) => pinned[t.id],
    recencyOf,
  );
  const chats = shown.map((t) => ({
    id: t.id,
    name: threadName[t.id] || "Chat",
    glyph: threadApp[t.id] ? (appByName(threadApp[t.id]) || {}).glyph || "▦" : null,
    active: t.id === activeId,
  }));
  // Only actions that would actually work right now: a group needs someone to
  // add, invites need the admin's say-so, apps need at least one registered.
  const others = roster.some((e) => e.user_id !== myUserId && e.public_key);
  const actions = [{ id: "new-chat", label: "New chat" }];
  if (others) actions.push({ id: "new-group", label: "New group" });
actions.push({ id: "discover", label: "Discover groups" });
  // Membership: only when the space sells any level, or you already subscribe.
  if (tiers.some((t) => t.price_cents > 0 || t.status)) actions.push({ id: "membership", label: "Membership" });
  if (inviteAllowed()) actions.push({ id: "invite", label: "Invite someone" });
  if (ENABLE_APPS && personalApps().length) actions.push({ id: "apps", label: "Open apps" });
  // Deliberately outside the apps gate: Admin is how an admin would switch
  // apps back on, so it must stay reachable when they're off.
  if (isAdmin()) actions.push({ id: "admin", label: "Open admin" });
  actions.push(
    { id: "add-device", label: "Add a device" },
    { id: "theme", label: "Theme" },
    { id: "edit-profile", label: "Edit profile" },
    { id: "leave", label: "Leave", danger: true },
  );
  return { chats, actions };
};
window.lchatPaletteRun = (kind, id) => {
  if (kind === "chat") return void openThreadById(id);
  const run = {
    "new-chat": () => showNewChat(),
    "new-group": () => showNewChat("group"),
    discover: showDiscover,
    membership: showMembership,
    invite: () => showNewChat("invite"),
    apps: showApps,
    admin: async () => {
      const id = await resolveAppThread("admin");
      if (id) openThread(id);
    },
    "add-device": addDevice,
    theme: showThemePicker,
    "edit-profile": editProfile,
    leave,
  }[id];
  if (run) run();
};

// A one-line snippet for the chat list: "Name: text" in groups, just text in DMs.
function previewText(t, data) {
  let body = (data.text || "").replace(/\s+/g, " ").trim();
  // The feed shows @mentions as the viewer's own names for people (#577); the
  // plain-text preview says the same thing (also rides into native notify).
  body = translateMentions(body, nicknameRenames());
  const atts = data.attachments || [];
  if (!body && atts.length) {
    const n = atts.length;
    if (atts.every((a) => a.type && a.type.startsWith("image/"))) {
      body = n > 1 ? `📷 ${n} photos` : "📷 Photo";
    } else {
      body = n > 1 ? `📎 ${n} files` : "📎 " + ((atts[0] && atts[0].name) || "File");
    }
  }
  // An action line ("Alice waves") already names the actor — skip the group
  // prefix so it doesn't double up ("Alice: Alice waves"). The prefix resolves
  // by uid like the bubble headers (#592) — my name for them, their current
  // name, then the payload snapshot.
  const who = (data.uid && displayNameFor(nicknames[data.uid], (roster.find((x) => x.user_id === data.uid) || {}).label)) || data.name;
  return t.kind === "group" && who && !data.action ? `${who}: ${body}` : body;
}

// Published label → my name for them, for every member I've renamed — the map
// translateMentions rewrites plain text with.
function nicknameRenames() {
  const map = {};
  for (const e of roster) {
    const nick = nicknames[e.user_id];
    if (nick && nick.name && e.label && nick.name !== e.label) map[e.label] = nick.name;
  }
  return map;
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
  // Snippets bake names in too (sender prefix, @mentions) — re-derive them
  // from their retained payloads with the labels/nicknames now in hand.
  for (const t of threads) if (previewPayload[t.id]) threadPreview[t.id] = previewText(t, previewPayload[t.id]);
}

// Recompute titles and repaint everywhere a name shows — the chat list, the open
// thread header, and the service worker's notification titles. For use after the
// app shell exists (post-boot: the key arriving, or a live label event).
async function refreshNamesUI() {
  await recomputeThreadNames(); // also re-derives the baked-name snippets
  renderThreadList();
  if (activeId) {
    const el = document.getElementById("thread-title");
    if (el) el.textContent = threadName[activeId] || "Chat";
    // A label change may mean a DM partner renamed themself past my nickname
    // for them (#577) — offer the keep/adopt choice (or clear a settled one).
    updateRenameBanner(threads.find((x) => x.id === activeId));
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
  // Open groups joined on another device were skipped at boot (their key
  // travels under the instance key) — re-fold the list now the key is here.
  await loadThreads();
  renderThreadList();
  // Member apps couldn't decrypt at boot without the key — register them now.
  await loadMemberAppsNow();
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
  wireSplitDivider();

  // Filter the chat list as you type (name match only; never sent anywhere) —
  // and search MESSAGES too (#586): matches from the local store render below
  // the (filtered) chat list. All local: nothing typed here leaves the device.
  const filter = document.getElementById("chat-filter");
  if (filter)
    filter.oninput = () => {
      chatFilter = filter.value.trim().toLowerCase();
      renderThreadList();
      scheduleMessageSearch(filter.value.trim());
    };

  // The funnel beside search: a small menu of list filters ("Show online
  // only" + People/Bots/Apps). Checkboxes apply live and the panel stays open
  // while ticking; it closes on outside click like the kebab. The funnel
  // highlights whenever any filter deviates from the show-everything default.
  const filterBtn = document.getElementById("filter-btn");
  const filterMenu = document.getElementById("filter-menu");
  if (filterBtn && filterMenu) {
    filterBtn.onclick = (e) => {
      e.stopPropagation();
      const open = filterMenu.classList.toggle("hidden");
      filterBtn.setAttribute("aria-expanded", String(!open));
    };
    document.addEventListener("click", (e) => {
      if (e.target !== filterBtn && !filterBtn.contains(e.target) && !filterMenu.contains(e.target)) {
        filterMenu.classList.add("hidden");
        filterBtn.setAttribute("aria-expanded", "false");
      }
    });
    for (const key of ["online", "people", "bots", "apps"]) {
      const cb = document.getElementById(`flt-${key}`);
      if (!cb) continue;
      cb.checked = chatFilters[key];
      cb.oninput = () => {
        chatFilters[key] = cb.checked;
        filterBtn.classList.toggle(
          "active",
          chatFilters.online || !chatFilters.people || !chatFilters.bots || !chatFilters.apps,
        );
        renderThreadList();
      };
    }
  }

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
  wireItem("menu-about", showSpaceInfo);
  wireItem("menu-theme", showThemePicker);
  wireItem("menu-add-device", addDevice);
  wireItem("menu-rename", editProfile);
  wireItem("menu-leave", leave);

  // Upgrade — revealed only on a free cloud-provisioned space in a real
  // browser. The checkout lives on the home page (this server has no billing
  // surface), and the native wrappers must not link out to external purchases
  // (App Store rules), so they stay quiet. Self-hosted instances have no
  // __entitlement and never see this.
  const inNativeWrapper =
    document.documentElement.classList.contains("native") ||
    !!(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.lchat);
  if (window.__entitlement === "free" && window.__homeOrigin && !inNativeWrapper) {
    document.getElementById("menu-upgrade").hidden = false;
    wireItem("menu-upgrade", () =>
      window.open(window.__homeOrigin + "/#upgrade=" + encodeURIComponent(location.host), "_blank"),
    );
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

  // The ▤ Views dropdown (beside the kebab): the chat's live views, plus
  // Memory as the persistent view of an AI DM. Rebuilt on every open, so it
  // always reflects the folded state of the thread you're looking at.
  const vmenu = document.getElementById("views-menu");
  const vmenuBtn = document.getElementById("views-menu-btn");
  const closeVMenu = () => vmenu.classList.add("hidden");
  vmenuBtn.onclick = (e) => {
    e.stopPropagation();
    closeTMenu(); // one header menu at a time
    if (!vmenu.classList.contains("hidden")) return closeVMenu();
    vmenu.replaceChildren();
    // The standing last item closes whatever the sidebar is showing — the
    // menu is the sidebar's home, so its off switch lives here too.
    const entries = [...viewsMenuEntries(activeId)];
    if (openPanelTitle[activeId]) entries.push({ label: "Close views sidebar", open: () => closeCommandPanel(activeId) });
    for (const entry of entries) {
      // A row is a DIV holding sibling buttons (open + remove) — a button
      // can't legally nest a button, and browsers eject the inner one.
      const row = document.createElement("div");
      row.className = "menu-item views-item";
      const b = document.createElement("button");
      b.className = "views-item-main";
      b.setAttribute("role", "menuitem");
      // A command row (Close) is plain text; view rows carry their glyph.
      if (entry.svg || entry.glyph) {
        const g = document.createElement("span");
        g.className = "views-item-glyph";
        if (entry.svg) g.innerHTML = entry.svg; // static in-code SVG, never data
        else g.textContent = entry.glyph;
        b.appendChild(g);
      }
      const l = document.createElement("span");
      l.className = "views-item-label";
      l.textContent = entry.label;
      b.appendChild(l);
      b.onclick = () => {
        closeVMenu();
        entry.open();
      };
      row.appendChild(b);
      // A bot view you're done with removes from here — the ✕ emits the
      // existing view.remove event, so it leaves for every member and device
      // (Memory and the close row aren't removable; they carry no remove).
      if (entry.remove) {
        const x = document.createElement("button");
        x.className = "views-item-x";
        x.setAttribute("aria-label", `Remove "${entry.label}"`);
        x.innerHTML = ICON_X; // static in-code SVG
        x.onclick = (e) => {
          e.stopPropagation();
          closeVMenu();
          entry.remove();
        };
        row.appendChild(x);
      }
      vmenu.appendChild(row);
    }
    vmenu.classList.remove("hidden");
  };
  document.addEventListener("click", (e) => {
    if (e.target !== vmenuBtn && !vmenu.contains(e.target)) closeVMenu();
  });
  // A view folding in (or out of) the open thread re-paints the button.
  document.addEventListener("lchat:views-changed", () => paintViewsMenu(activeId));
  // Mirror what the sidebar is showing: the button reads "Open" at rest and
  // the open view's own name while one is up (additive observer — the
  // command-host embed keeps the set-slot).
  addCommandPanelObserver((threadId, spec) => {
    openPanelTitle[threadId] = (spec && spec.title) || "";
    if (threadId === activeId) paintViewsMenu(threadId);
  });

  // Per-thread kebab (thread header): rename group / view members.
  const tmenu = document.getElementById("thread-menu");
  const tmenuBtn = document.getElementById("thread-menu-btn");
  tmenuBtn.innerHTML = ICON_MORE_VERTICAL; // static in-code SVG (icons.js)
  const backBtn = document.getElementById("back-btn");
  if (backBtn) backBtn.innerHTML = ICON_CHEVRON_LEFT;
  const closeTMenu = () => tmenu.classList.add("hidden");
  tmenuBtn.onclick = (e) => {
    e.stopPropagation();
    closeVMenu(); // one header menu at a time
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
  document.getElementById("thread-apps").onclick = () => {
    closeTMenu();
    manageGroupApps();
  };
  document.getElementById("thread-pin").onclick = () => {
    closeTMenu();
    togglePin();
  };
  document.getElementById("thread-mute").onclick = () => {
    closeTMenu();
    toggleMute();
  };
  document.getElementById("thread-close").onclick = () => {
    closeTMenu();
    closeChat();
  };
  document.getElementById("thread-end").onclick = () => {
    closeTMenu();
    endConversation();
  };
  document.getElementById("thread-leave").onclick = () => {
    closeTMenu();
    leaveGroup();
  };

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
  pendingJoinThread = justJoined || pendingJoinThread; // the welcome conversation's "Say hi" chip needs it later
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
  // reopened); the default list hides closed chats. Both bands (pinned, then the
  // rest) are ordered most-recent-first: last_at is the last message's time, with
  // created_at as the fallback so a brand-new empty chat sorts by when it was made
  // (mirrors the server's ORDER BY). This is what floats a chat to the top the
  // moment it has new activity — the active chat and your own sends included.
  const recencyOf = (t) => t.last_at || t.created_at || 0;
  let base = chatFilter
    ? threads.filter((t) => (threadName[t.id] || "").toLowerCase().includes(chatFilter))
    : threads.filter((t) => !hidden[t.id]);
  // The funnel menu: category checkboxes (People/Bots/Apps), then online-only.
  const filtering = chatFilters.online || !chatFilters.people || !chatFilters.bots || !chatFilters.apps;
  if (filtering) {
    const others = (t) =>
      (t.members || [])
        .filter((id) => id !== myUserId)
        .map((id) => roster.find((x) => x.user_id === id))
        .map((e) => ({ agent: !!(e && e.is_agent), presence: (e && e.presence) || "" }));
    base = base.filter((t) => {
      const o = others(t);
      if (!chatFilters[chatCategory(!!threadApp[t.id], o)]) return false;
      return !chatFilters.online || onlineFilterKeeps(o);
    });
  }
  const shown = pinnedFirst(base, (t) => pinned[t.id], recencyOf);
  if (!shown.length) {
    const empty = document.createElement("p");
    empty.className = "thread-empty-note";
    empty.textContent = chatFilters.online
      ? "No one's online right now."
      : filtering
        ? "No chats match your filters."
        : "No chats match your search.";
    list.appendChild(empty);
    return;
  }
  for (const t of shown) {
    const row = document.createElement("button");
    row.className = "thread-row" + (t.id === activeId ? " active" : "");
    row.dataset.id = t.id;

    // DM/self rows show the person's profile photo; groups use initials (group
    // photos are thread-scoped — phase 2). An app-thread shows the app's glyph.
    const appName = threadApp[t.id];
    if (appName) {
      const app = appByName(appName);
      const av = document.createElement("span");
      av.className = "avatar app-avatar";
      // An app can ship an avatar image (Eleven wears the app icon); the glyph
      // stays the fallback. In-code URLs only — never user content.
      if (app && app.avatar) {
        av.style.backgroundImage = `url(${app.avatar})`;
        av.style.backgroundSize = "cover";
        av.setAttribute("role", "img");
        av.setAttribute("aria-label", (app && app.title) || appName);
      } else {
        appGlyphInto(av, app);
      }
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
      // An app may present as a persona rather than a tool (the setup thread is
      // "Eleven", badged BOT) — senderKind overrides the generic APP chip.
      const a = appByName(appName);
      if (a && a.senderKind) {
        name.appendChild(agentTag(true, a.senderKind));
      } else {
        const badge = document.createElement("span");
        badge.className = "app-badge";
        badge.textContent = "app";
        name.appendChild(badge);
      }
    }
    // An app thread with no activity yet falls back to its one-line blurb, so
    // the name doesn't sit alone, vertically centred (matches the native rows).
    const blurb = appName ? (appByName(appName) || {}).blurb : "";
    const previewLine = threadPreview[t.id] || blurb;
    if (previewLine) {
      const prev = document.createElement("span");
      prev.className = "thread-row-preview";
      prev.textContent = previewLine;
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
    if (muted[t.id]) {
      const mu = document.createElement("span");
      mu.className = "thread-row-mute";
      mu.innerHTML = ICON_MUTE; // static in-code SVG (safe)
      mu.setAttribute("role", "img");
      mu.setAttribute("aria-label", "Muted");
      meta.appendChild(mu);
    }
    // A muted chat never escalates: no unread dot (the mute icon marks the
    // state instead — state is never color alone).
    const dot = document.createElement("span");
    dot.className = "unread-dot" + (unread[t.id] && !muted[t.id] ? " on" : "");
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
  const ownerApp = threadApp[id] && appByName(threadApp[id]);
  // A logo-bearing app heads its thread with the mark itself — no photo
  // loader, no initials fallback (paintAvatar can't draw an inline SVG).
  if (ownerApp && !ownerApp.avatar && ownerApp.logo) {
    el.classList.add("avatar", "app-avatar");
    el.classList.remove("zoomable");
    el.onclick = null;
    appGlyphInto(el, ownerApp);
    return;
  }
  let loader;
  if (ownerApp && ownerApp.avatar) loader = () => Promise.resolve(ownerApp.avatar); // e.g. Eleven's app icon
  else if (t && t.kind === "group") loader = () => threadAvatarFor(id);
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
// threadHasAIPeer: is this a DM whose other member is an AI agent? Gates the
// memory surfaces (docs/eleven-memory.md) — the ⋮ Memory item and the Views
// dropdown's persistent Memory entry.
function threadHasAIPeer(id) {
  const t = threads.find((x) => x.id === id);
  if (!t || t.kind !== "dm") return false;
  return (t.members || []).some((uid) => {
    const e = roster.find((x) => x.user_id === uid);
    return e && e.is_agent && e.kind === "ai";
  });
}

// viewsMenuEntries: what the ▤ Views dropdown offers for a thread — Memory
// (the persistent view of an AI DM) first, then every live bot view, newest
// first (the same order /views shows). Empty = the button hides.
function viewsMenuEntries(id) {
  const entries = [];
  if (threadHasAIPeer(id)) entries.push({ svg: ICON_BRAIN, label: "Memory", open: () => openMemoryPanel(id) });
  const st = appStateFor(id, "views");
  const views = st && Array.isArray(st.views) ? st.views : [];
  for (const v of views.slice().reverse()) {
    entries.push({
      glyph: v.glyph || "▤",
      label: v.title,
      open: () => openThreadView(id, v.id),
      remove: () => {
        // If the sidebar is showing this very view, close it with the removal.
        if (openPanelTitle[id] === v.title) closeCommandPanel(id);
        emitAppEvent(id, { type: "view.remove", id: v.id });
      },
    });
  }
  return entries;
}

// paintViewsMenu shows the ▤ button only where the dropdown has something to
// offer. Called from paintThreadHeader and whenever a view folds (views.js
// pokes lchat:views-changed), so a view arriving mid-conversation surfaces
// the button without a reload.
const openPanelTitle = {}; // threadId → title of the open command panel ("" = none)

function paintViewsMenu(id) {
  const wrap = document.getElementById("views-menu-wrap");
  if (!wrap) return;
  wrap.classList.toggle("hidden", !id || (viewsMenuEntries(id).length === 0 && !openPanelTitle[id]));
  // At rest the button offers "Open"; while a view is up it names it — the
  // header tells you where you are, not just what exists.
  const label = document.getElementById("views-menu-label");
  if (label) label.textContent = (id && openPanelTitle[id]) || "Open";
}

function paintThreadHeader(id) {
  const t = threads.find((x) => x.id === id);
  const isGroup = t && t.kind === "group";
  const title = document.getElementById("thread-title");
  title.textContent = threadName[id] || "Chat";
  // In a DM, the name in the header opens the other person's profile card
  // (photo + "about me") — the counterpart of a group's tappable member count.
  const other = !isGroup && t ? (t.members || []).find((uid) => uid !== myUserId) : null;
  title.onclick = other ? () => viewProfile(other) : null;
  title.style.cursor = other ? "pointer" : "";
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
  if (isGroup) {
    // "· N online" counts people only — bots hold sockets around the clock, so
    // counting them would pin every room at its bot count and say nothing.
    let online = 0;
    for (const id of members) {
      if (id === myUserId) continue;
      const e = roster.find((x) => x.user_id === id);
      if (e && !e.is_agent && e.presence === "online") online++;
    }
    sub.textContent =
      memberCountLabel(members.length - bots - agents, bots, agents) + (online ? ` · ${online} online` : "");
  } else if (t && t.kind === "dm") {
    // The status line under the person's name: dot + Online/Away/Offline.
    // Bots read Online while their sidecar is connected — an honest health
    // light. Blank only when the state is unknown (keyless invitee).
    const other = members.find((id) => id !== myUserId);
    setPresenceLine(sub, rosterPresence(other));
  } else {
    sub.textContent = "";
  }
  sub.onclick = isGroup ? () => showMembers() : null; // tap "N members" → member list
  sub.style.cursor = isGroup ? "pointer" : "";
  // The kebab is always available (every chat can be closed); the group-only
  // items (add / edit / members / apps / leave) show only for groups.
  document.getElementById("thread-menu-wrap").style.display = "";
  for (const gid of ["thread-add", "thread-edit", "thread-members", "thread-apps", "thread-leave"]) {
    const el = document.getElementById(gid);
    if (el) el.style.display = isGroup ? "" : "none";
  }
  document.getElementById("thread-pin").textContent = pinned[id] ? "Unpin chat" : "Pin chat";
  document.getElementById("thread-mute").textContent = muted[id] ? "Unmute chat" : "Mute chat";
  paintViewsMenu(id);
  // End conversation is a DM-only act (issue #578) — and once ended, the
  // banner's Reopen is the way back, so the item hides on a closed DM too.
  document.getElementById("thread-end").style.display = t && t.kind === "dm" && !dmClosed[id] ? "" : "none";
  paintViewToggle(id);
  paintHeaderAvatar(id);
}

// The [Chat | Split | Interface] view toggle sits beside the kebab, for two
// kinds of thread. A COMPANION app-thread gets Chat = the conversation; Split =
// both side by side (desktop only — there's no room to split on mobile);
// Interface = the app's interactive UI (its glyph, ⏰ for Reminders). A GROUP
// chat with apps added (⋮ → Add apps) gets the same bar with one button per
// added app — the shared widget bar every member sees. Seed of a fuller view
// picker (a dropdown) later.
function paintViewToggle(id) {
  const head = document.querySelector(".thread-head");
  const menuWrap = document.getElementById("thread-menu-wrap");
  let toggle = document.getElementById("view-toggle");
  const owner = threadApp[id];
  // Only a companion app-thread has more than one view to switch between; a
  // takeover app (no chatMessage) owns the whole surface, and a chat-only app
  // (the setup conversation) has just its chat — neither gets a toggle.
  const companion = !!owner && appWantsChatView(owner) && !appChatOnly(owner);
  const groupApps = !owner && chatAppFor(id) ? groupAppsFor(id) : [];
  if (!head || (!companion && !groupApps.length)) {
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
  const view = appThreadView[id] || (companion ? appDefaultView(owner) : "chat");
  // On a narrow layout there's no split — it collapses to Chat, so Chat reads as
  // active and the (desktop-only) Split button is hidden.
  const narrow = matchMedia("(max-width: 720px)").matches;
  const active = narrow && view === "split" ? "chat" : view;
  toggle.textContent = "";
  const mk = (label, sym, isActive, splitOnly, onTap) => {
    const b = document.createElement("button");
    b.type = "button";
    b.className = "view-toggle-btn" + (isActive ? " active" : "") + (splitOnly ? " split-only" : "");
    b.title = label;
    b.setAttribute("aria-label", label);
    b.setAttribute("aria-pressed", String(isActive));
    b.textContent = sym;
    b.onclick = onTap;
    return b;
  };
  toggle.append(
    mk("Chat", "💬", active === "chat", false, () => setAppThreadView(id, "chat")),
    mk("Split", "◫", active === "split", true, () => setAppThreadView(id, "split")),
  );
  if (companion) {
    const glyph = (appByName(owner) || {}).glyph || "▦";
    toggle.append(mk("Interface", glyph, active === "interface", false, () => setAppThreadView(id, "interface")));
    return;
  }
  // Group chat: one button per added app. Tapping one shows THAT app — beside
  // the chat first (desktop), and a SECOND tap gives it the full pane; mobile
  // has no split, so it goes straight to full-pane. Tapping a DIFFERENT app's
  // button keeps the current view and just swaps which app the pane shows.
  const sel = groupAppSelection(id);
  for (const a of groupApps) {
    toggle.append(
      mk(a.title || a.name, a.glyph || "▦", active === "interface" && sel === a.name, false, () => {
        const cur = appThreadView[id] || "chat";
        const wasSel = groupAppSelection(id);
        groupAppView[id] = a.name;
        if (cur === "chat") setAppThreadView(id, narrow ? "interface" : "split");
        else if (cur === "split" && (narrow || wasSel === a.name)) setAppThreadView(id, "interface");
        else if (cur === "interface" && wasSel === a.name) return; // already the active segment
        else {
          // Same view, different app — swap the pane in place.
          renderGroupAppPane(id);
          paintViewToggle(id);
        }
      }),
    );
  }
}

// Switch an app-thread's (or group-with-apps chat's) view (chat | split |
// interface). Both panes are already mounted, so this only flips the layout —
// instant, no re-render or re-fetch (a group's app pane re-renders from
// already-folded state).
function setAppThreadView(id, view) {
  const cur = appThreadView[id] || (threadApp[id] ? appDefaultView(threadApp[id]) : "chat");
  if (cur === view) return;
  if (!threadApp[id] && !groupAppsFor(id).length) return;
  appThreadView[id] = view;
  applyAppThreadView(id);
  renderGroupAppPane(id);
  paintViewToggle(id);
}

// The added app a group chat's Interface pane shows: the sticky per-session
// choice while that app is still added, else the first added app (or null).
function groupAppSelection(id) {
  const added = groupAppsFor(id);
  if (!added.length) return null;
  const pick = groupAppView[id];
  return added.some((a) => a.name === pick) ? pick : added[0].name;
}

// Render a group chat's selected added app into the Interface pane — the same
// pane a companion app-thread uses, so the split CSS applies unchanged. ctx is
// bound to the GROUP thread: the app's emits land in the group's encrypted log,
// folded by every member. Cleared in the chat view so #interface-pane:empty
// collapses it and the conversation takes the full width.
function renderGroupAppPane(id) {
  if (threadApp[id]) return; // a companion app-thread's pane isn't ours to touch
  const iface = document.getElementById("interface-pane");
  if (!iface || id !== activeId) return;
  const sel = groupAppSelection(id);
  if (!sel || (appThreadView[id] || "chat") === "chat") {
    iface.textContent = "";
    return;
  }
  renderMiniApp(id, sel, iface);
}

// After a group thread's fold reveals or changes its added apps (open, live
// event, reconnect catch-up), refresh the three places that reflect them: the
// header widget bar, the split layout, and the Interface pane itself.
function refreshGroupAppsUI(id) {
  if (id !== activeId || threadApp[id] || !chatAppFor(id)) return;
  if (!groupAppsFor(id).length) delete appThreadView[id]; // last app removed → back to plain chat
  applyAppThreadView(id);
  paintViewToggle(id);
  renderGroupAppPane(id);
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
  markThreadRead(id); // …and tell the server, so your other devices clear too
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
  updateRenameBanner(threads.find((x) => x.id === id));
  document.getElementById("tt").classList.add("show-thread");
  renderThreadList();

  // A personal app-thread (chat or interface view) or a chat-app thread renders
  // full-pane (no original feed / composer). An app-thread defaults to its chat
  // view — a DM with its bot — with the header toggle switching to the interface view.
  // Mount the thread's surface. renderAppFor → chatAppFor looks the thread up
  // in `threads`, so a thread that isn't loaded yet (opened programmatically
  // during onboarding, or right after a Discover/auto join) resolves to
  // "no feed". Fetch once and retry rather than falling through — otherwise
  // the block below would leave the PREVIOUS thread's pane showing.
  let renderApp = renderAppFor(id);
  if (!renderApp && !threads.some((t) => t.id === id)) {
    await loadThreads();
    if (myOpen !== openSeq) return; // a newer open superseded us
    renderThreadList();
    renderApp = renderAppFor(id);
  }
  if (renderApp) {
    await openAppThreadView(id, myOpen, renderApp, threadApp[id] || null);
    return;
  }
  // No feed to mount for this thread. Never leave the outgoing thread's feed
  // sitting under the new header (the onboarding-then-join bug: Eleven's
  // messages showing "in" the just-opened group) — clear the pane. stashAppPane
  // above only detaches the old root when it was cached, so an uncached pane
  // (e.g. the onboarding conversation) would otherwise linger here.
  const pane = document.getElementById("app-pane");
  if (pane) pane.textContent = "";
  setAppThreadMode(false);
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

// A NEW/updated app is available (a bot build, App Studio, or a custom-app
// install). Rather than reload the page out from under someone, surface a
// subtle, dismissible offer in the sidebar — inline, never a floating toast.
// "Later" hides it; the next apps_changed re-offers. Reloading is the reliable
// pickup for every tier (member apps also register live, so they already work).
function offerAppReload() {
  const b = document.getElementById("app-update-banner");
  if (!b) return;
  b.textContent = "";
  b.classList.remove("hidden");
  const msg = document.createElement("div");
  msg.className = "update-banner-msg";
  msg.textContent = "A new app is available.";
  const row = document.createElement("div");
  row.className = "update-banner-row";
  const reload = document.createElement("button");
  reload.className = "update-banner-btn primary";
  reload.textContent = "Reload";
  reload.onclick = () => location.reload();
  const later = document.createElement("button");
  later.className = "update-banner-btn";
  later.textContent = "Later";
  later.onclick = () => b.classList.add("hidden");
  row.append(reload, later);
  b.append(msg, row);
}

// ---- tamper evidence (docs/tamper-evidence.md, integrity.js) -------------
// The client verifies the instance's signed checkpoint chain and gossips its
// verified head inside encrypted payloads — the server can't read the gossip,
// so it can't selectively strip it, and two members shown different histories
// betray the fork to each other. Detection only: alerts surface via the
// /integrity command, never a banner (that UX needs its own pass).
const integrity = createIntegrity({
  store: localStorage,
  fetchPage: (after) =>
    fetch(`/api/checkpoints?token=${encodeURIComponent(session.token)}&after=${after}`).then((r) => (r.ok ? r.json() : null)),
  // A new integrity FAILURE raises the banner (a pulled self-check via
  // /integrity is enough for "all clear"; a failure has to come find you).
  onAlert: () => renderIntegrityBanner(),
});
let integrityTimer = null; // slow poll while the socket is open

// sampleIntegrity proves a few messages this device holds are committed to the
// verified chain (docs/tamper-evidence.md client sampling). Picks random
// cached messages, hashes their stored ciphertext the way the server did
// (ciphertextHash = sha256 hex of the blob string), and asks integrity.js to
// check the inclusion proofs against roots it trusts. Cheap + best-effort;
// runs after each poll (so roots exist to check against).
async function sampleIntegrity() {
  try {
    const ids = storeCachedThreadIds();
    if (!ids.length) return;
    const samples = [];
    // A couple of threads, a few messages each — enough that, across many
    // members over time, the whole DB is covered probabilistically.
    for (const tid of shuffleTake(ids, 2)) {
      for (const row of shuffleTake(storeRecentMessages(tid, 60), 3)) {
        if (row && row.id && row.blob) {
          samples.push({ msgId: row.id, blobHash: await sha256Hex(row.blob) });
        }
      }
    }
    if (!samples.length) return;
    await integrity.sampleAndVerify(samples, (msgId) =>
      fetch(`/api/checkpoint-proof?token=${encodeURIComponent(session.token)}&msg=${msgId}`).then((r) => (r.ok ? r.json() : null)),
    );
    renderIntegrityBanner(); // a bad-proof would have raised an alert
  } catch {
    /* best-effort: a failed sample never disrupts the app */
  }
}

// sha256Hex of a string's UTF-8 bytes — matches the server's ciphertextHash
// (sha256 hex of the stored blob string).
async function sha256Hex(str) {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(str));
  return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

// shuffleTake returns up to n random elements (Fisher–Yates on a copy).
function shuffleTake(arr, n) {
  const a = arr.slice();
  for (let i = a.length - 1; i > 0; i--) {
    const j = Math.floor(Math.random() * (i + 1));
    [a[i], a[j]] = [a[j], a[i]];
  }
  return a.slice(0, n);
}

// Plain-language line per alert kind — members, not developers. Every kind
// here is a server misbehaviour the E2E rule is meant to make impossible to
// hide; the wording says what it means and what to do, without jargon.
function integrityAlertMessage(kind) {
  switch (kind) {
    case "gossip-fork":
      return "Your record of this space's history disagrees with another member's. A trustworthy server shows everyone the same history — this one may not have.";
    case "rollback":
      return "This space's server served an older version of its history than your device had already verified.";
    case "withheld":
      return "Another member has verified activity in this space that this space's server won't show you.";
    case "bad-signature":
    case "malformed":
      return "This space's activity record failed its cryptographic check — it may have been altered.";
    case "broken-link":
    case "bad-chain-hash":
    case "gap":
    case "row-drift":
      return "This space's activity record doesn't hold together as it should — a sign it may have been altered.";
    case "bad-proof":
      return "The server couldn't prove one of your messages is in this space's activity record — a sign the record may have been altered.";
    case "key-substitution":
      return "The key shown for someone you invited isn't the one they set up with. The server may have swapped in its own key to read your messages — don't share anything sensitive, and check with them on another channel.";
    default:
      return "This space failed an integrity check.";
  }
}

// renderIntegrityBanner shows/updates the top failure band from the monitor's
// unresolved alerts. Called on every new alert and once on boot (a failure
// recorded in a past session must greet you). Never shown for "all clear".
function renderIntegrityBanner() {
  const el = document.getElementById("integrity-banner");
  if (!el) return;
  const alerts = integrity.unresolvedAlerts();
  if (!alerts.length) {
    el.classList.add("hidden");
    el.replaceChildren();
    return;
  }
  const latest = alerts[alerts.length - 1];
  el.replaceChildren();
  const icon = document.createElement("span");
  icon.className = "ib-icon";
  icon.textContent = "⚠️";
  icon.setAttribute("aria-hidden", "true");
  const text = document.createElement("div");
  text.className = "ib-text";
  const title = document.createElement("div");
  title.className = "ib-title";
  title.textContent = alerts.length > 1 ? `Integrity check failed (${alerts.length} alerts)` : "Integrity check failed";
  const body = document.createElement("div");
  body.textContent = `${integrityAlertMessage(latest.kind)} Keep this device — its records are the evidence — and contact your space's admin.`;
  text.append(title, body);
  const actions = document.createElement("div");
  actions.className = "ib-actions";
  const details = document.createElement("button");
  details.type = "button";
  details.className = "ib-primary";
  details.textContent = "What's this?";
  details.addEventListener("click", () => {
    // Answer in place: run /integrity so the full read-out lands in the open
    // feed as a private notice (same sink the composer uses for commands).
    if (activeId) runCommand("/integrity", activeId, (r) => appendNotice(activeId, r));
  });
  const dismiss = document.createElement("button");
  dismiss.type = "button";
  dismiss.textContent = "Dismiss";
  dismiss.addEventListener("click", () => {
    integrity.acknowledge();
    renderIntegrityBanner();
  });
  actions.append(details, dismiss);
  el.append(icon, text, actions);
  el.classList.remove("hidden");
}

// takeGossip inspects and strips a decrypted payload's `_ckpt` before anything
// downstream (folds, previews, app snapshots, the sandbox) sees it. Applied at
// EVERY message-decrypt site, live and history alike — the host chooses which
// path a message arrives by, so gossip that only counted when live would let
// it route damning messages through catch-up. countPeer guards the stats:
// own echoes and history refolds compare (evidence is evidence) but don't
// inflate "peer heads compared".
function takeGossip(payload, countPeer) {
  if (payload && payload._ckpt) {
    try {
      integrity.gossipIn(payload._ckpt, { countPeer: !!countPeer });
    } catch {}
    delete payload._ckpt;
  }
  return payload;
}

registerFloorCommand("/integrity", {
  desc: "Check this space's tamper-evidence chain (only visible to you)",
  run: (_args, _threadId, reply) => {
    const st = integrity.state();
    const lines = [];
    if (!st.head) {
      lines.push("No verified checkpoints yet — the chain starts with this space's first activity.");
    } else {
      lines.push(`Verified head: entry ${st.head.seqTo}, chain ${st.head.chain.slice(0, 12)}…`);
      if (st.stats.lastPollAt) lines.push(`Last checked: ${new Date(st.stats.lastPollAt).toLocaleString()}`);
      lines.push(st.sigOk ? "Signatures: verified (Ed25519)" : "Signatures: not checked (this browser lacks WebCrypto Ed25519); hash chain still verified");
      const seen = st.stats.gossipSeen || 0;
      if (seen) lines.push(`Peer heads compared: ${seen} (${st.stats.gossipMatch || 0} matched)`);
      const verified = st.stats.sampleVerified || 0;
      if (verified) lines.push(`Your messages proven in the record: ${verified.toLocaleString()}`);
      // KT: members you invited who are keyed but published no bind-MAC — an
      // older client (normal during rollout) or, post-rollout, a possible
      // downgrade worth a second look.
      if (bindUnverifiedCount) {
        lines.push(
          bindUnverifiedCount === 1
            ? "1 member you invited couldn't be key-verified (older client, or worth checking)."
            : `${bindUnverifiedCount.toLocaleString()} members you invited couldn't be key-verified (older clients, or worth checking).`,
        );
      }
    }
    if (st.alerts && st.alerts.length) {
      lines.push(`⚠️ ${st.alerts.length} integrity alert(s) — latest: ${st.alerts.at(-1).kind}. Keep this device's records and contact your admin.`);
    } else {
      lines.push("No integrity alerts.");
    }
    reply({ text: lines.join("\n") });
  },
});

// ---- mini-apps ----------------------------------------------------------
// Mini-app events ride the exact same encrypted-message path as chat: the app
// only produces a typed payload, and the transport wraps it with the same
// envelope (name/uid/ts) chat uses, encrypts to the thread key, and sends it.
setEmitTransport((threadId, event) => {
  const key = threadKeys[threadId];
  if (!key || !ws || ws.readyState !== WebSocket.OPEN) return Promise.resolve(false);
  const payload = { ...event, name: session.name, ts: Date.now() };
  if (myUserId) payload.uid = myUserId;
  // Tuck our verified chain head into the encrypted payload (tamper-evidence
  // gossip) — peers compare it against their own view; apps never see it.
  const head = integrity.gossipOut();
  if (head) payload._ckpt = head;
  return encrypt(key, payload).then((blob) => {
    ws.send(JSON.stringify({ type: "msg", thread_id: threadId, blob }));
    return true;
  });
});

// Connected third-party services (docs/connected-services.md). The privileged
// half of the connect app — the parts an app can't do itself because they need
// the session keypair, roster public keys, and the socket. Two moves:
//  • store: seal a credential to your OWN key and PUT the opaque blob (the server
//    stores ciphertext it can't read);
//  • request: reopen it locally and hand a bot a SHORT-LIVED grant sealed to that
//    bot's public key. The bot never gets your long-lived token — only a copy
//    that self-expires, sealed so only it can open it.
// Web-only: the native embed never holds userPriv, so both no-op there.
// Find a chat that has a bot in it (prefer a DM) — the bot is the actor that does
// connected-service work (docs/connected-services.md).
// Find the best thread to hand a connected-service op to. Only the default agents
// (Eleven/Claude) run the connect handler, so rank agents: the always-present
// assistant Eleven first, then Claude, then any AI bot; never the write-only
// Announcer, and prefer a lower-ranked custom bot only if nothing better exists.
// (A proper per-bot "handles connect" capability flag is the real fix — see
// docs/connected-services.md — this heuristic covers the default fleet.)
function agentRank(e) {
  if (!e || !e.is_agent || !e.public_key) return -1;
  if (/announcer/i.test(e.label || "")) return -1;
  if (/eleven/i.test(e.label || "")) return 3;
  if (/claude/i.test(e.label || "")) return 2;
  if (e.kind === "ai") return 1;
  return 0;
}

function findBotThread() {
  let best = null;
  for (const t of threads) {
    for (const id of t.members || []) {
      if (id === myUserId) continue;
      const e = roster.find((x) => x.user_id === id);
      const r = agentRank(e);
      if (r < 0) continue;
      const score = r * 2 + (t.kind === "dm" ? 1 : 0); // prefer higher-ranked bot, then a DM
      if (!best || score > best.score) best = { thread: t, bot: e, score };
    }
  }
  return best ? { thread: best.thread, bot: best.bot } : null;
}

// Poll a thread for the bot's sealed connect.token reply (the OAuth result).
async function awaitConnectToken(threadId, key, service, tries = 24) {
  for (let i = 0; i < tries; i++) {
    await new Promise((r) => setTimeout(r, 500));
    const r = await fetch(`/api/messages?thread=${encodeURIComponent(threadId)}&token=${encodeURIComponent(session.token)}&limit=20`);
    const { messages = [] } = r.ok ? await r.json() : {};
    for (const m of messages) {
      try {
        const p = await decrypt(key, m.blob);
        if (p.type === "connect.token" && p.service === service) return p.sealed;
      } catch {}
    }
  }
  return null;
}

// Poll a thread for the bot's connect.result reply to one op, matched by the
// request id we minted (rid) so a stale/older result for the same service can't
// be mistaken for this one. Returns the whole payload ({ domains } or { error }).
async function awaitConnectResult(threadId, key, rid, tries = 24) {
  for (let i = 0; i < tries; i++) {
    await new Promise((r) => setTimeout(r, 500));
    const r = await fetch(`/api/messages?thread=${encodeURIComponent(threadId)}&token=${encodeURIComponent(session.token)}&limit=20`);
    const { messages = [] } = r.ok ? await r.json() : {};
    for (const m of messages) {
      try {
        const p = await decrypt(key, m.blob);
        if (p.type === "connect.result" && p.rid === rid) return p;
      } catch {}
    }
  }
  return null;
}

let oauthPending = null; // { service, state }
const oauthCfgCache = {}; // service -> { client_id, authorize_url, redirect_uri }
let oauthCompleting = false; // true while a returned code is being exchanged (drives the "Connecting…" state)

// Fetch + cache the broker's public OAuth config. The connect surface warms this
// on render so the Connect click can open the popup DIRECTLY at the authorize URL:
// a blank popup navigated afterwards (window.open("") then .location=) is rejected
// by DNSimple (the blob/access-control 400), a direct top-level nav is not.
async function loadOAuthCfg(service) {
  if (oauthCfgCache[service]) return oauthCfgCache[service];
  try {
    const r = await fetch(`/api/oauth/config?service=${encodeURIComponent(service)}&token=${encodeURIComponent(session.token)}`);
    const cfg = r.ok ? await r.json() : null;
    if (cfg && cfg.client_id) oauthCfgCache[service] = cfg;
    return cfg;
  } catch {
    return null;
  }
}

// Send the whole tab to the provider's authorize page. DNSimple rejects popup /
// programmatic-window navigations (the blob/access-control 400); only a top-level
// tab navigation works — and this is also what the native app wants (consent in
// the system browser). `state` carries this instance's origin (base64url) so the
// broker relays the code back here, plus a nonce for CSRF matching; we stash the
// pending {service,state} in sessionStorage because module state is lost across
// the full-tab round-trip. The browser never holds a secret.
function openAuthorize(service, cfg, cap) {
  if (!session.userPriv) return { ok: false, error: "connecting services isn't supported in the native app yet" };
  if (!cfg || !cfg.client_id || !cfg.authorize_url || !cfg.redirect_uri)
    return { ok: false, error: `${service} isn't set up for OAuth on this server yet` };
  const nonce = bytesToB64url(crypto.getRandomValues(new Uint8Array(16)));
  const state = bytesToB64url(new TextEncoder().encode(location.origin)) + "." + nonce;
  // The access cap the member chose rides the round-trip so the completion can
  // seal it into the stored credential — least privilege is picked BEFORE the
  // provider is ever visited.
  sessionStorage.setItem("lchat_oauth", JSON.stringify({ service, state, cap: cap || "read" }));
  let url =
    `${cfg.authorize_url}?response_type=code&client_id=${encodeURIComponent(cfg.client_id)}` +
    `&redirect_uri=${encodeURIComponent(cfg.redirect_uri)}&state=${encodeURIComponent(state)}`;
  // Providers whose manifests declare OAuth scopes get them on the authorize
  // URL, matched to the chosen cap (scopes_write only when the member asked
  // for read & write) — the provider-side token is then no broader than the
  // cap it will live under. Scope-less manifests (DNSimple, GitHub Apps —
  // which scope at install time) send no scope param, exactly as before.
  const scopes = cap === "write" && Array.isArray(cfg.scopes_write) && cfg.scopes_write.length ? cfg.scopes_write : cfg.scopes;
  if (Array.isArray(scopes) && scopes.length) url += `&scope=${encodeURIComponent(scopes.join(" "))}`;
  location.assign(url);
  return { ok: true };
}

// On the way back (the app booted at "/" after the callback stashed the code),
// finish the exchange. Runs on ws.onopen when roster/threads are loaded; no-ops
// unless there's a returned code waiting. Idempotent — clears the pending entry.
async function completeOAuthReturn() {
  let pend;
  try {
    pend = JSON.parse(sessionStorage.getItem("lchat_oauth") || "null");
  } catch {
    pend = null;
  }
  if (!pend) return;
  if (pend.error) {
    sessionStorage.removeItem("lchat_oauth");
    window.dispatchEvent(new CustomEvent("lchat:connected-changed", { detail: { text: `${pend.service || "Connection"} cancelled.` } }));
    return;
  }
  if (!pend.code || oauthCompleting) return; // no code yet (still at consent), or already completing
  oauthCompleting = true;
  window.dispatchEvent(new CustomEvent("lchat:connected-changed")); // repaint into "Connecting…"
  let text;
  try {
    await completeOAuth(pend, pend.code);
    text = `${pend.service} connected — the server never saw your token.`;
  } catch (err) {
    text = `Couldn't connect ${pend.service}: ${err.message}`;
  }
  // Clear pending state BEFORE the repaint (dispatchEvent is synchronous — clearing
  // in a finally after the dispatch would leave the surface stuck on "Connecting…").
  oauthCompleting = false;
  sessionStorage.removeItem("lchat_oauth");
  window.dispatchEvent(new CustomEvent("lchat:connected-changed", { detail: { text } }));
}

// After the popup relays the one-time code (the verifier stayed here in memory),
// hand code+verifier to the bot; it exchanges (no client secret) and returns the
// token sealed to us; we store it client-encrypted. The browser never does the
// exchange (CORS) and never holds a secret.
async function completeOAuth(pend, code) {
  const target = findBotThread();
  if (!target) throw new Error("start a chat with a bot first — it does the work");
  const key = threadKeys[target.thread.id];
  if (!key || !ws || ws.readyState !== WebSocket.OPEN) throw new Error("not connected right now");
  const msg = { type: "connect.oauth", service: pend.service, code, state: pend.state, name: session.name, ts: Date.now() };
  if (myUserId) msg.uid = myUserId;
  ws.send(JSON.stringify({ type: "msg", thread_id: target.thread.id, blob: await encrypt(key, msg) }));
  const sealed = await awaitConnectToken(target.thread.id, key, pend.service);
  if (!sealed) throw new Error("the bot didn't hand back a token — is it running?");
  const opened = await openSealed(sealed, session.userPriv);
  // Expiring-token providers hand back {secret, refresh, expires_at}; store
  // the whole pair (absent fields drop out of the JSON) so ops can rotate it.
  // The access cap chosen before the consent trip rides into the credential,
  // as does the credential's kind — mixed-scheme providers (Linear) send an
  // OAuth token as Bearer where a pasted key goes in the header bare.
  await storeCredential(pend.service, { ...opened, cap: pend.cap, kind: "oauth" });
}

// Seal a credential object to the member's OWN key and store the opaque blob —
// the storage half of connecting, shared by the OAuth completion and the
// renewed-pair path (a bot rotating an expired token mid-op). `cap` is the
// member's connect-time access choice ("read" | "write"); it lives inside the
// sealed blob, so the server never learns it and only this member's devices
// can read or change it.
async function storeCredential(service, cred) {
  const me = roster.find((e) => e.user_id === myUserId);
  const blob = await sealForPub(me.public_key, { secret: cred.secret, refresh: cred.refresh, expires_at: cred.expires_at, cap: cred.cap, kind: cred.kind });
  const r = await fetch(`/api/connected/${encodeURIComponent(service)}`, {
    method: "PUT",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ token: session.token, blob }),
  });
  if (!r.ok) throw new Error(`couldn't save the connection (${r.status})`);
}

// The shared preamble of every connected-service op: locate the bot channel and
// reopen the member's stored credential. Returns { target, key, opened } on
// success, { error } otherwise. The reopened secret never leaves this module —
// callers reseal it into a short-lived grant addressed to the bot's own key.
async function openOpChannel(service) {
  if (!session.userPriv) return { error: "connecting services isn't supported in the native app yet" };
  const target = findBotThread();
  if (!target) return { error: "start a chat with a bot first — it does the work" };
  const key = threadKeys[target.thread.id];
  if (!key || !ws || ws.readyState !== WebSocket.OPEN) return { error: "not connected right now" };
  const r = await fetch(`/api/connected/${encodeURIComponent(service)}?token=${encodeURIComponent(session.token)}`);
  const got = r.ok ? await r.json() : {};
  if (!got.connected || !got.blob) return { error: `you haven't connected ${service} yet` };
  let opened;
  try {
    opened = await openSealed(got.blob, session.userPriv);
  } catch {
    return { error: "couldn't reopen your stored credential" };
  }
  return { target, key, opened };
}

// Run one registry op through the bot (the generalized sibling of the legacy
// dnsimple-shaped requestData below): seal a short-lived, ACCESS-SCOPED grant
// to the bot's key — a "read" grant cannot run a write op — send `connect.op`
// with the manifest's named args, and await the structured `connect.result`
// matched by rid. Used by the service_op consent chip and exposed to apps as
// ctx.host.connected.requestOp.
async function requestOp(service, op, args, access, ttlMs = 120000, src = "") {
  const ch = await openOpChannel(service);
  if (ch.error) return { ok: false, error: ch.error };
  // The connection's cap is the ceiling the member set when they connected:
  // a read-only connection never mints a write grant, whatever asked for it —
  // the refusal happens HERE, before any grant exists, so a tampered chip or
  // an over-eager proposal has nothing to escalate.
  if (!capAllows(ch.opened.cap, access)) {
    return { ok: false, error: `you connected ${service} read-only — change its access in Integrations to allow writes` };
  }
  const rid = bytesToB64url(crypto.getRandomValues(new Uint8Array(12)));
  const grant = await sealForPub(ch.target.bot.public_key, {
    service,
    token: ch.opened.secret,
    exp: Date.now() + ttlMs,
    access: access || "read",
    // Expiring-token providers: the refresh token + expiry ride in the grant
    // so the bot can rotate a stale pair mid-op (absent fields drop out).
    refresh: ch.opened.refresh,
    token_expires_at: ch.opened.expires_at,
    // The credential's kind rides too: mixed-scheme providers (Linear) need
    // the executor to send an OAuth token as Bearer where a pasted key goes
    // in the header bare.
    kind: ch.opened.kind,
  });
  const payload = { type: "connect.op", service, op, args: args || {}, grant, rid, name: session.name, ts: Date.now() };
  // Chip-originated ops are the bot's own proposals: tagging them lets the
  // sidecar answer a FAILURE in the bot's voice (a plain-language explanation
  // in-thread) — app-surface fetches stay untagged and render their own errors.
  if (src) payload.src = src;
  if (myUserId) payload.uid = myUserId;
  ws.send(JSON.stringify({ type: "msg", thread_id: ch.target.thread.id, blob: await encrypt(ch.key, payload) }));
  const res = await awaitConnectResult(ch.target.thread.id, ch.key, rid);
  if (!res) return { ok: false, error: "the bot didn't respond — is it running?" };
  if (res.error) return { ok: false, error: res.error };
  // The bot rotated the pair mid-op and sealed the fresh one to us: re-store
  // it (best-effort — the op itself already succeeded) so the next op starts
  // from the live pair. Providers' refresh tokens are single-use, so this
  // device (the one that triggered the rotation) is the one that persists it.
  if (res.renewed) {
    try {
      // The rotated pair inherits the connection's cap — rotation refreshes
      // the token, never the member's access choice. A rotated pair is an
      // OAuth pair by construction (only they carry refresh tokens).
      await storeCredential(service, { ...(await openSealed(res.renewed, session.userPriv)), cap: ch.opened.cap, kind: "oauth" });
    } catch {}
  }
  return { ok: true, ...res };
}

// Start a read-only research session (the service_research chip): seal a
// short-lived READ grant per service to the bot — reads are within every cap,
// so a read-only connection joins a research session freely — send ONE
// connect.research with the goal, and wait for the quick ack (the answer
// itself arrives as a normal bot reply in the thread). Renewed token pairs
// (a provider rotation mid-research) come back on `<rid>.renew`; a background
// poll re-stores them so the connection outlives the rotation.
async function requestResearch(services, goal) {
  const ttlMs = 10 * 60 * 1000;
  const grants = {};
  const caps = {};
  let target = null;
  let key = null;
  for (const service of services) {
    const ch = await openOpChannel(service);
    if (ch.error) return { ok: false, error: ch.error };
    target = ch.target;
    key = ch.key;
    caps[service] = ch.opened.cap;
    grants[service] = await sealForPub(ch.target.bot.public_key, {
      service,
      token: ch.opened.secret,
      exp: Date.now() + ttlMs,
      access: "read",
      refresh: ch.opened.refresh,
      token_expires_at: ch.opened.expires_at,
      kind: ch.opened.kind,
    });
  }
  const rid = bytesToB64url(crypto.getRandomValues(new Uint8Array(12)));
  const payload = { type: "connect.research", goal, grants, rid, name: session.name, ts: Date.now() };
  if (myUserId) payload.uid = myUserId;
  ws.send(JSON.stringify({ type: "msg", thread_id: target.thread.id, blob: await encrypt(key, payload) }));
  const ack = await awaitConnectResult(target.thread.id, key, rid);
  if (!ack) return { ok: false, error: "the bot didn't respond — is it running?" };
  if (ack.error) return { ok: false, error: ack.error };
  pollResearchRenewals(target.thread.id, key, rid, caps);
  return { ok: true, bot: target.bot.label || "the bot" };
}

// After a research session, quietly watch (~2 min) for a `<rid>.renew` result
// carrying rotated token pairs, and re-store each under its connection's cap.
// Best-effort: the session already answered; this only keeps expiring-token
// connections (GitHub Apps) alive past the rotation their research consumed.
async function pollResearchRenewals(threadId, key, rid, caps) {
  for (let i = 0; i < 40; i++) {
    await new Promise((r) => setTimeout(r, 3000));
    const res = await awaitConnectResult(threadId, key, rid + ".renew", 1);
    if (!res || !res.renewed) continue;
    for (const [service, sealed] of Object.entries(res.renewed)) {
      try {
        // Rotated pairs are OAuth pairs by construction.
        await storeCredential(service, { ...(await openSealed(sealed, session.userPriv)), cap: caps[service], kind: "oauth" });
      } catch {}
    }
    return;
  }
}

setHostBridge({
  connected: {
    // cap is the member's access choice for this connection ("read" |
    // "write"); it's sealed into the credential blob alongside the token.
    async store(service, secret, cap) {
      if (!session.userPriv) return { ok: false, error: "connecting services isn't supported in the native app yet" };
      const me = roster.find((e) => e.user_id === myUserId);
      if (!me || !me.public_key) return { ok: false, error: "your encryption key isn't ready yet" };
      // A pasted token is a personal key — kind "pat" keeps the manifest's
      // header scheme (Linear: bare) where OAuth tokens force Bearer.
      const blob = await sealForPub(me.public_key, { secret, cap: cap || "read", kind: "pat" });
      const r = await fetch(`/api/connected/${encodeURIComponent(service)}`, {
        method: "PUT",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: session.token, blob }),
      });
      return r.ok ? { ok: true } : { ok: false, error: `couldn't save (${r.status})` };
    },
    // Re-seal the stored credential under a different access cap — the member
    // changing their mind in Integrations without re-pasting or re-consenting
    // at the provider. Requires their presence (userPriv) like every open.
    async setCap(service, cap) {
      if (!session.userPriv) return { ok: false, error: "connecting services isn't supported in the native app yet" };
      try {
        const r = await fetch(`/api/connected/${encodeURIComponent(service)}?token=${encodeURIComponent(session.token)}`);
        const got = r.ok ? await r.json() : {};
        if (!got.connected || !got.blob) return { ok: false, error: `you haven't connected ${service} yet` };
        const opened = await openSealed(got.blob, session.userPriv);
        await storeCredential(service, { ...opened, cap: cap === "write" ? "write" : "read" });
        return { ok: true };
      } catch (e) {
        return { ok: false, error: (e && e.message) || "couldn't update the connection" };
      }
    },
    // The connected service names, so the surface can show what's linked.
    async list() {
      const r = await fetch(`/api/connected?token=${encodeURIComponent(session.token)}`);
      return r.ok ? (await r.json()).services || [] : [];
    },
    // The service whose returned OAuth code is being exchanged (or waiting to
    // be), else "" — so the surface can show that row as "Connecting…" instead
    // of flashing "Not connected". Truthy/falsy for old callers.
    pending() {
      try {
        const p = JSON.parse(sessionStorage.getItem("lchat_oauth") || "null");
        if (oauthCompleting) return (p && p.service) || "dnsimple";
        return p && p.code ? p.service || "dnsimple" : "";
      } catch {
        return "";
      }
    },
    async disconnect(service) {
      const r = await fetch(`/api/connected/${encodeURIComponent(service)}?token=${encodeURIComponent(session.token)}`, { method: "DELETE" });
      window.dispatchEvent(new CustomEvent("lchat:connected-changed", { detail: { text: r.ok ? `Disconnected ${service}.` : "" } }));
      return { ok: r.ok };
    },
    // Warm the OAuth config so the Connect click can open the popup directly.
    prepare(service) {
      loadOAuthCfg(service);
    },
    // Whether the broker has an OAuth app for this service — the catalog only
    // renders a "Connect with X" button when the flow can actually start
    // (otherwise the row offers paste-a-token alone).
    async oauthReady(service) {
      const cfg = await loadOAuthCfg(service);
      return !!(cfg && cfg.client_id && cfg.authorize_url && cfg.redirect_uri);
    },
    // Open the authorize popup. If config is already warm (the surface prefetched
    // it), open synchronously so the click's user-gesture is kept and the popup
    // navigates DIRECTLY to the URL. Uncached (a very fast click) falls back to a
    // fetch-then-open, which the browser may block — rare, given the prefetch.
    startOAuth(service, cap) {
      const cached = oauthCfgCache[service];
      if (cached) return Promise.resolve(openAuthorize(service, cached, cap));
      return loadOAuthCfg(service).then((cfg) => openAuthorize(service, cfg, cap));
    },
    request(service, op, arg, ttlMs = 120000) {
      return (async () => {
        const ch = await openOpChannel(service);
        if (ch.error) return { ok: false, error: ch.error };
        const grant = await sealForPub(ch.target.bot.public_key, { service, token: ch.opened.secret, exp: Date.now() + ttlMs });
        const payload = { type: "connect.op", service, op, domain: arg, grant, name: session.name, ts: Date.now() };
        if (myUserId) payload.uid = myUserId;
        ws.send(JSON.stringify({ type: "msg", thread_id: ch.target.thread.id, blob: await encrypt(ch.key, payload) }));
        return { ok: true, bot: ch.target.bot.label || "the bot" };
      })();
    },
    // Like request(), but a request/response round-trip: the bot answers with a
    // structured, non-rendering `connect.result` (matched by rid) that we return
    // to the caller — so an app (e.g. the DNSimple companion) can render the data
    // itself instead of it just landing as a chat message. Same grant model: the
    // token is sealed to the bot for one op, opened only in its trust domain.
    requestData(service, op, arg, ttlMs = 120000) {
      return (async () => {
        // Legacy dnsimple wire shape (`domain: arg`, un-scoped grant) — kept
        // byte-identical for the existing DNSimple companion; new callers use
        // requestOp with named args + an access-scoped grant.
        const ch = await openOpChannel(service);
        if (ch.error) return { ok: false, error: ch.error };
        const rid = bytesToB64url(crypto.getRandomValues(new Uint8Array(12)));
        const grant = await sealForPub(ch.target.bot.public_key, { service, token: ch.opened.secret, exp: Date.now() + ttlMs });
        const payload = { type: "connect.op", service, op, domain: arg, grant, rid, name: session.name, ts: Date.now() };
        if (myUserId) payload.uid = myUserId;
        ws.send(JSON.stringify({ type: "msg", thread_id: ch.target.thread.id, blob: await encrypt(ch.key, payload) }));
        const res = await awaitConnectResult(ch.target.thread.id, ch.key, rid);
        if (!res) return { ok: false, error: "the bot didn't respond — is it running?" };
        if (res.error) return { ok: false, error: res.error };
        return { ok: true, ...res };
      })();
    },
    // The registry-driven op runner: manifest-named args + an access-scoped
    // grant. Same request/response round-trip as requestData.
    requestOp,
    // The integrations catalog the instance serves (the manifest registry):
    // [{ id, name, category, auth, ops }, …]. null when the fetch fails, so the
    // surface can fall back rather than render an empty catalog.
    async catalog() {
      try {
        const r = await fetch(`/api/integrations?token=${encodeURIComponent(session.token)}`);
        if (!r.ok) return null;
        const j = await r.json();
        return Array.isArray(j.services) ? j.services : null;
      } catch {
        return null;
      }
    },
    // Whether one service has a stored credential, plus its access cap when a
    // key is present to open the blob locally ("read" | "write"; undefined =
    // a legacy, cap-less connection). The blob itself never leaves this module.
    async status(service) {
      try {
        const r = await fetch(`/api/connected/${encodeURIComponent(service)}?token=${encodeURIComponent(session.token)}`);
        const got = r.ok ? await r.json() : {};
        const out = { connected: !!got.connected };
        if (out.connected && got.blob && session.userPriv) {
          try {
            out.cap = (await openSealed(got.blob, session.userPriv)).cap;
          } catch {}
        }
        return out;
      } catch {
        return { connected: false };
      }
    },
  },
  // The /gif app's scoped Giphy doorway (apps never fetch — the host does, and
  // only to *.giphy.com, which the CSP pins). This is the client-side sibling
  // of the unfurl exception: the SERVER never sees the search, the pick, or
  // the bytes — Giphy sees the query from the member's own client. The API
  // key is the member's own (the panel asks on first use — free at
  // developers.giphy.com) and lives in THIS device's localStorage: it's a
  // public client identifier, not a secret, and it never touches the server.
  gif: {
    hasKey() {
      try {
        return !!localStorage.getItem(GIPHY_KEY_STORE);
      } catch {
        return false;
      }
    },
    // Store (or clear, with "") the member's key. Returns the trimmed value.
    setKey(k) {
      const key = String(k || "").trim();
      try {
        if (key) localStorage.setItem(GIPHY_KEY_STORE, key);
        else localStorage.removeItem(GIPHY_KEY_STORE);
      } catch {}
      return key;
    },
    // Search returns the raw data[] page — or a reason string: "key" (no key
    // stored yet), "auth" (Giphy rejected the key), null (network/other), so
    // the panel can ask for a key exactly when one is the problem.
    async search(q, limit = 24) {
      let key = "";
      try {
        key = localStorage.getItem(GIPHY_KEY_STORE) || "";
      } catch {}
      if (!key) return "key";
      const base = "https://api.giphy.com/v1/gifs/";
      const url = q
        ? `${base}search?api_key=${encodeURIComponent(key)}&q=${encodeURIComponent(q)}&limit=${limit}&rating=pg-13`
        : `${base}trending?api_key=${encodeURIComponent(key)}&limit=${limit}&rating=pg-13`;
      try {
        const r = await fetch(url, { signal: AbortSignal.timeout(15000) });
        if (r.status === 401 || r.status === 403) return "auth";
        if (!r.ok) return null;
        return (await r.json()).data || [];
      } catch (e) {
        console.error("gif search failed:", e);
        return null;
      }
    },
    // Download one rendition's bytes — Giphy hosts only, size-capped (checked
    // again after download; Content-Length can be absent). Failures log the
    // step, so a native shell's unified log shows WHERE a post died.
    async bytes(url, maxBytes) {
      try {
        const u = new URL(url);
        if (u.protocol !== "https:" || !(u.hostname === "giphy.com" || u.hostname.endsWith(".giphy.com"))) {
          console.error("gif bytes refused non-giphy url");
          return null;
        }
        const r = await fetch(u, { signal: AbortSignal.timeout(30000) });
        if (!r.ok) {
          console.error("gif bytes fetch not ok:", r.status);
          return null;
        }
        const buf = new Uint8Array(await r.arrayBuffer());
        if (maxBytes && buf.length > maxBytes) {
          console.error("gif bytes over cap:", buf.length);
          return null;
        }
        return buf;
      } catch (e) {
        console.error("gif bytes failed:", e);
        return null;
      }
    },
    // Encrypt + upload bytes AS-IS to the thread's blob store (no image
    // re-encode — an animated GIF must survive; the caller already bounded the
    // size), returning the attachment metadata that rides inside the payload.
    async upload(threadId, bytes, meta = {}) {
      const key = threadKeys[threadId];
      if (!key || !bytes || !bytes.length || bytes.length > MAX_UPLOAD) return null;
      try {
        const enc = await encryptBytes(key, bytes);
        const id = await uploadEncrypted(threadId, enc);
        const att = { id, name: meta.name || "gif.gif", type: meta.type || "image/gif", size: bytes.length };
        if (meta.w) att.w = meta.w;
        if (meta.h) att.h = meta.h;
        return att;
      } catch (e) {
        console.error("gif upload failed:", e);
        return null;
      }
    },
  },
});

// Where the member's own Giphy key lives (see the hostBridge.gif note above).
const GIPHY_KEY_STORE = "lchat-giphy-key";

// The OAuth popup lands on /oauth/<service>/callback, which postMessages the
// one-time code back here; we hold the matching verifier. Complete on receipt.
window.addEventListener("message", (e) => {
  if (e.origin !== location.origin || !e.data || e.data.source !== "lchat-oauth") return;
  const pend = oauthPending;
  if (!pend || e.data.state !== pend.state) return;
  oauthPending = null;
  const done = (text) => window.dispatchEvent(new CustomEvent("lchat:connected-changed", { detail: { text } }));
  if (e.data.error || !e.data.code) return done(`${pend.service} connection cancelled.`);
  completeOAuth(pend, e.data.code)
    .then(() => done(`${pend.service} connected — the server never saw your token.`))
    .catch((err) => done(`Couldn't connect ${pend.service}: ${err.message}`));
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
  // A thread with no other members (self threads — the setup conversation, app
  // threads): notices there are implicitly private, so no "Only visible to you".
  soloThread: (threadId) => {
    const t = threads.find((x) => x.id === threadId);
    return !!t && t.kind === "self";
  },
  react: async (threadId, targetSid, emoji, on, targetUid) => {
    const key = threadKeys[threadId];
    if (!key || !ws || ws.readyState !== WebSocket.OPEN) return false;
    const payload = {
      type: "reaction",
      targetSid,
      emoji,
      on,
      name: session.name || "",
      uid: myUserId,
      ts: Date.now(),
    };
    // The fold (chat.js "chat.reaction") keys reactions by (emoji, uid) and
    // drops uid-less events — without an identity the reaction can't render
    // or be un-reacted, so don't send one.
    if (!myUserId) return false;
    // The reacted-to message's author, riding inside the ciphertext: push
    // handlers (sw.js, the iOS NSE) use it to show the reaction only to the
    // author — the server never learns whose message it was. Absent for
    // legacy uid-less messages (then no one is notified).
    if (targetUid) payload.targetUid = targetUid;
    try {
      const blob = await encrypt(key, payload);
      ws.send(JSON.stringify({ type: "msg", thread_id: threadId, blob }));
      return true;
    } catch {
      return false;
    }
  },
  del: (threadId, messageId, blobIds) => {
    if (!ws || ws.readyState !== WebSocket.OPEN) return;
    const frame = { type: "delete", thread_id: threadId, message_id: messageId };
    // The server can't see which blobs a message referenced (they're inside the
    // ciphertext), so the app — which can — reports them for GC on delete.
    if (blobIds && blobIds.length) frame.blob_ids = blobIds;
    ws.send(JSON.stringify(frame));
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
  loadBlob: (threadId, att, onProgress) => loadBlob(att.id, threadId, att.type, onProgress),
  upload: (threadId, file, onProgress) => chatAppUpload(threadId, file, onProgress),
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
  // A member's current (client-decrypted) roster name by uid, "" when unknown —
  // the bubble-header lookup, my own name for them winning (#577). Deliberately
  // no "Someone" fallback, so the renderer can fall through to the payload's
  // name snapshot.
  memberName: (uid) => {
    const e = roster.find((x) => x.user_id === uid);
    return displayNameFor(nicknames[uid], e && e.label);
  },
  // Mentions: the roster's (client-decrypted) display names, and the original
  // tap-a-mention member menu (Message them …). Deliberately the PUBLISHED
  // names, not my nicknames — a mention travels as text every member must
  // resolve, so "@Dermo" would highlight for no one else.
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
  // The chip text for a matched @mention: my name for them when I have one
  // (#577). Read-side only — matching, the menu, and the wire text all stay
  // on published names; only what THIS viewer sees on the chip changes.
  mentionDisplay: (label) => {
    const entry = roster.find((e) => e.label === label);
    return (entry && displayNameFor(nicknames[entry.user_id], entry.label)) || label;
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
    if (owner) {
      const a = appByName(owner);
      return (a && a.chatIntro) || null;
    }
    // A person-to-person DM gets one too, so a brand-new chat isn't a blank
    // void before the first message (or while a typing indicator runs).
    const t = threads.find((x) => x.id === threadId);
    if (t && t.kind === "dm") {
      const other = (t.members || []).find((uid) => uid !== myUserId);
      const name = other && rosterLabel(other);
      if (name) return `This is the start of your chat with ${name}.`;
    }
    // An open community group opens with a start marker that invites the first
    // hello — a stranger arriving from Discover lands in a room that greets
    // them rather than a blank feed. Persists as the history's first row (it
    // scrolls up as the conversation grows); the count stays current as people
    // join (the intro re-renders when its text changes — see chat.js).
    if (t && t.kind === "group" && t.visibility === "open") {
      const name = threadName[threadId] || "this group";
      const n = (t.members || []).length;
      const who = n === 1 ? "There's 1 person here." : `There are ${n} people here.`;
      return `This is the start of the conversation in ${name}. ${who} Say hi!`;
    }
    return null;
  },
  icons: { reply: ICON_REPLY, edit: ICON_EDIT, react: ICON_REACT, trash: ICON_TRASH, x: ICON_X, play: ICON_PLAY, copy: ICON_COPY, mute: ICON_MUTE, report: ICON_REPORT },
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
  // Moderation (issue #578): the muted-people set lives here in the shell
  // (sealed prefs blob, synced across devices); the app folds a muted member's
  // messages into a quiet stub and offers Mute/Unmute in the message menu.
  mutedPerson: (uid) => mutedPeople.has(uid),
  setPersonMuted: (uid, on) => setPersonMuted(uid, on),
  // Report a message (issue #578): the sheet lives in the shell — it holds
  // the roster and the keys that seal the report to each admin.
  reportMessage: (threadId, m) => openReportSheet({ uid: m.uid, threadId, message: m }),
  // Closed DMs (issue #578): the app swaps its composer for the closed banner
  // and offers Reopen; the server owns the state, the shell mirrors it.
  dmClosed: (threadId) => !!dmClosed[threadId],
  reopenDM: async (threadId) => {
    try {
      const r = await fetch(`/api/threads/${encodeURIComponent(threadId)}/reopen-dm`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: session.token }),
      });
      if (r.ok) {
        dmClosed[threadId] = false;
        hidden[threadId] = false;
        renderThreadList();
        renderActiveSurfaces(); // swap the banner back to the composer
        return { ok: true };
      }
      const body = await r.json().catch(() => ({}));
      return { ok: false, error: body.error || "server" };
    } catch {
      return { ok: false, error: "network" };
    }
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
// POST encrypted bytes to the blob store, reporting upload progress (0..1) via
// onProgress. Uses XHR because fetch() can't observe request-body upload progress
// (and streaming request bodies aren't supported on Safari/iOS).
function uploadEncrypted(threadId, bytes, onProgress) {
  return new Promise((resolve, reject) => {
    const xhr = new XMLHttpRequest();
    xhr.open(
      "POST",
      `/api/upload?token=${encodeURIComponent(session.token)}&thread=${encodeURIComponent(threadId)}`,
    );
    if (onProgress && xhr.upload) {
      xhr.upload.onprogress = (e) => { if (e.lengthComputable) onProgress(e.loaded / e.total); };
    }
    xhr.onload = () => {
      if (xhr.status >= 200 && xhr.status < 300) {
        try { resolve(JSON.parse(xhr.responseText).id); } catch { reject(new Error("bad upload response")); }
      } else {
        reject(new Error("upload " + xhr.status));
      }
    };
    xhr.onerror = () => reject(new Error("upload network error"));
    xhr.send(bytes);
  });
}

async function chatAppUpload(threadId, file, onProgress) {
  const key = threadKeys[threadId];
  if (!key || !file) return "generic";
  const isImage = !!(file.type && file.type.startsWith("image/"));
  const isVideo = !!(file.type && file.type.startsWith("video/"));
  // Any file type uploads — it's an opaque encrypted blob to the server, and
  // the name/MIME ride inside the payload. Size stays the only gate.
  try {
    // Every blob is tagged with its thread so the server can GC it with the
    // thread / when the referencing message is deleted — it never sees the blob
    // id (it's inside the encrypted payload). The thread id isn't secret to it.
    const post = async (bytes, onProg) => {
      const enc = await encryptBytes(key, bytes);
      return uploadEncrypted(threadId, enc, onProg);
    };
    if (isImage) {
      const { bytes, type, w, h, bh } = await processImage(file);
      if (bytes.length > MAX_UPLOAD) return "photo";
      const id = await post(bytes);
      const att = { id, name: (file.name || "photo").replace(/\.[^.]+$/, "") + ".jpg", type, w, h };
      if (bh) att.bh = bh;
      return att;
    }
    if (isVideo) {
      // Send-and-play: encrypt the clip whole + upload it, plus a client-extracted
      // poster frame (the server can't make one — it only holds ciphertext). Dims
      // and duration ride inside the encrypted payload as attachment metadata.
      const bytes = new Uint8Array(await file.arrayBuffer());
      if (bytes.length > MAX_VIDEO_UPLOAD) return "video";
      // Extract the poster concurrently with the clip upload (independent work),
      // so it doesn't delay the progress bar starting to move.
      const metaPromise = videoMeta(file);
      const id = await post(bytes, onProgress);
      const att = { id, name: file.name || "video", type: file.type || "video/mp4", size: bytes.length };
      const meta = await metaPromise;
      if (meta) {
        if (meta.w) att.w = meta.w;
        if (meta.h) att.h = meta.h;
        if (meta.dur) att.dur = Math.round(meta.dur);
        if (meta.posterBytes) {
          try { att.poster = await post(meta.posterBytes); } catch { /* poster is optional */ }
        }
      }
      return att;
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
  if (!embed) storePutMessages(threadId, msgs).catch(() => {});
  for (const m of msgs) await chatAppFoldMessage(threadId, m);
  if (threadId === activeId) renderActiveSurfaces();
  return msgs.length;
}

// ---- message search (#586) -------------------------------------------------
// Search over the local store: rows decrypt lazily into an in-MEMORY index
// (search.js — never written anywhere), then queries are instant scans.
// Everything is local; the query never leaves the device. Results render in
// the sidebar (#msg-results) below the name-filtered chat list; a row jumps
// to the message in its thread. "Search earlier messages" walks incomplete
// threads' full history into the store (runBackfill), streaming new hits in,
// cancellable — the #228 time machine.
const searchIdx = new SearchIndex(async (row, tid) => {
  try {
    const data = await decrypt(threadKeys[tid], row.blob);
    // Only plain chat prose is searchable — typed app events and reactions
    // have no text a member would hunt for.
    if (data.type || !data.text) return null;
    return { text: data.text, name: data.name || "", ts: data.ts || row.created_at * 1000 };
  } catch {
    return null;
  }
});

// The threads search covers: every chat-feed thread we hold a key for.
function searchableThreads() {
  return threads.filter((t) => chatAppFor(t.id) && threadKeys[t.id]);
}

let searchSeq = 0;
let searchTimer = null;
let searchBackfill = null; // { controller } while the deep walk runs
let searchActiveTarget = null; // .msg element carrying the sticky .search-active highlight
let searchActiveHitKey = null; // "tid:sid" of the currently jumped-to result, for row styling

// Sticky highlight is separate from .flash (which always fades on its own):
// it stays on the jumped-to message until another result is picked or the
// search ends, at which point this clears it.
function clearSearchHighlight() {
  if (searchActiveTarget) searchActiveTarget.classList.remove("search-active");
  searchActiveTarget = null;
  searchActiveHitKey = null;
}

function scheduleMessageSearch(query) {
  clearTimeout(searchTimer);
  const box = document.getElementById("msg-results");
  if (!box) return;
  if (!query || query.length < 2) {
    // Leaving search cancels any deep walk — its watermark persists, so a
    // later "Search earlier messages" resumes where it stopped.
    if (searchBackfill) searchBackfill.controller.abort();
    searchSeq++;
    box.classList.add("hidden");
    box.textContent = "";
    clearSearchHighlight();
    return;
  }
  searchTimer = setTimeout(() => runMessageSearch(query), 250);
}

async function runMessageSearch(query) {
  const mySeq = ++searchSeq;
  // Stream: render after each thread's ensure, so a big space's first search
  // shows hits as they decrypt instead of a long blank box.
  for (const t of searchableThreads()) {
    await searchIdx.ensureThread(t.id, await storeAllMessages(t.id));
    if (mySeq !== searchSeq) return; // superseded while decrypting
    renderSearchResults(query);
  }
}

// The results scaffold persists across renders: ONE aria-live status node
// whose text mutates (a recreated live region isn't reliably announced, and
// two would double-speak), a list rebuilt per render, and a single footer
// slot (the deeper-search affordance / the walk's Stop control — the latter
// outside the live region so it isn't re-announced).
function resultsScaffold() {
  const box = document.getElementById("msg-results");
  if (!box) return null;
  if (!box.firstChild) {
    const status = document.createElement("div");
    status.className = "msg-results-count";
    status.setAttribute("aria-live", "polite");
    const list = document.createElement("div");
    const footer = document.createElement("div");
    box.append(status, list, footer);
  }
  const [status, list, footer] = box.children;
  return { box, status, list, footer };
}

function renderSearchResults(query) {
  const s = resultsScaffold();
  if (!s) return;
  const hits = searchIdx.query(query);
  s.box.classList.remove("hidden");
  let statusText = hits.length
    ? `${hits.length}${hits.length === 50 ? "+" : ""} message${hits.length === 1 ? "" : "s"}`
    : "No messages found";
  // The deep walk's narration shares the single live region — one voice.
  if (searchBackfill) statusText += ` · ${searchBackfill.progress}`;
  if (s.status.textContent !== statusText) s.status.textContent = statusText;
  s.list.textContent = "";
  for (const h of hits) {
    const row = document.createElement("button");
    row.type = "button";
    row.className = "msg-result";
    const top = document.createElement("div");
    top.className = "msg-result-top";
    const who = document.createElement("span");
    who.className = "msg-result-who";
    who.textContent = h.name || "Someone";
    const where = document.createElement("span");
    where.className = "msg-result-where";
    where.textContent = `${threadName[h.tid] || "Chat"} · ${relTime(Math.floor(h.ts / 1000))}`;
    top.append(who, where);
    const snip = document.createElement("div");
    snip.className = "msg-result-snippet";
    snip.textContent = snippetFor(h.text, query);
    row.append(top, snip);
    const key = `${h.tid}:${h.id}`;
    if (key === searchActiveHitKey) row.classList.add("active");
    row.onclick = () => {
      searchActiveHitKey = key;
      for (const r of s.list.children) r.classList.toggle("active", r === row);
      jumpToMessage(h.tid, h.id);
    };
    s.list.appendChild(row);
  }
  renderSearchFooter(query);
}

// The footer slot: "Search earlier messages…" while any thread's history is
// partial, or the running walk's Stop control. Guarded by searchSeq so a slow
// mark read can't append a stale button over a newer render's footer.
async function renderSearchFooter(query) {
  const s = resultsScaffold();
  if (!s) return;
  if (searchBackfill) {
    s.footer.replaceChildren(searchBackfill.cancel);
    return;
  }
  const mySeq = searchSeq;
  const incomplete = [];
  for (const t of searchableThreads()) {
    const mark = await storeBackfillMark(t.id);
    if (!mark || !mark.complete) incomplete.push(t.id);
  }
  if (mySeq !== searchSeq || searchBackfill) return; // superseded meanwhile
  s.footer.textContent = "";
  if (!incomplete.length) return;
  const btn = document.createElement("button");
  btn.type = "button";
  btn.className = "msg-result-deeper";
  btn.textContent = "Search earlier messages…";
  btn.onclick = () => startDeepSearch(query, incomplete);
  s.footer.replaceChildren(btn);
}

async function startDeepSearch(query, threadIds) {
  if (searchBackfill) return; // one walk at a time
  const controller = new AbortController();
  const cancel = document.createElement("button");
  cancel.type = "button";
  cancel.className = "msg-result-cancel";
  cancel.textContent = "Stop searching";
  cancel.onclick = () => controller.abort();
  searchBackfill = { controller, cancel, progress: "Searching…" };
  renderSearchResults(query); // swaps the footer button for Stop
  try {
    for (const tid of threadIds) {
      if (controller.signal.aborted) break;
      await storeRunBackfill(tid, (before) => fetchMessagePage(tid, before), {
        signal: controller.signal,
        onPage: async ({ oldestAt, rows }) => {
          // Narrate how deep we've dug; index ONLY this page's rows (the
          // seen-set dedupes) — re-reading the whole thread per page would
          // make a long walk O(pages²).
          if (searchBackfill) {
            const d = oldestAt ? new Date(oldestAt * 1000) : null;
            searchBackfill.progress = d
              ? `Searching back to ${d.toLocaleDateString([], { month: "long", year: "numeric" })}…`
              : "Searching…";
          }
          await searchIdx.ensureThread(tid, rows || []);
          const q = (document.getElementById("chat-filter") || {}).value || "";
          if (q.trim().length >= 2) renderSearchResults(q.trim());
        },
      });
    }
  } finally {
    searchBackfill = null;
    const q = (document.getElementById("chat-filter") || {}).value || "";
    if (q.trim().length >= 2) renderSearchResults(q.trim());
  }
}

// One history page for the backfill walk (before=0 ⇒ the most recent page).
async function fetchMessagePage(threadId, before) {
  const q = before ? `&before=${before}&limit=200` : "&limit=200";
  const r = await (
    await fetch(`/api/messages?token=${encodeURIComponent(session.token)}&thread=${encodeURIComponent(threadId)}${q}`)
  ).json();
  return r.messages || [];
}

// Open the hit's thread and land on the message: page history back (bounded,
// DOM-guided — the oldest rendered bubble's data-id is the cursor) until the
// sid is in the feed, then reuse the reply-jump's scroll + flash.
async function jumpToMessage(tid, sid) {
  await openThread(tid);
  const pane = document.getElementById("app-pane");
  const feed = pane && pane.querySelector(".chatapp-feed");
  if (!feed) return;
  for (let i = 0; i < 12 && !feed.querySelector(`.msg[data-id="${sid}"]`); i++) {
    const first = feed.querySelector(".msg[data-id]");
    const oldest = first ? +first.dataset.id : 0;
    if (!oldest || oldest <= sid) break;
    if (!(await chatAppLoadOlder(tid, oldest))) break;
  }
  scrollToMessage(feed, sid);
  // Move focus with the navigation (the result button may now be hidden —
  // mobile swaps the sidebar for the thread — and focus must never strand on
  // an offscreen control). The bubble itself takes it; a deleted/never-found
  // target falls back to the composer.
  const target = feed.querySelector(`.msg[data-id="${sid}"]`);
  if (searchActiveTarget && searchActiveTarget !== target) searchActiveTarget.classList.remove("search-active");
  searchActiveTarget = target;
  if (target) target.classList.add("search-active");
  const focusEl = target || document.querySelector(".chatapp-root .composer .composer-input");
  if (focusEl) {
    if (target) target.tabIndex = -1;
    focusEl.focus({ preventScroll: true });
  }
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
        const data = takeGossip(await decrypt(threadKeys[threadId], m.blob), false);
        if (isAppType(data.type)) foldEvent(threadId, data, { id: m.id, ts: data.ts });
      } catch {}
    }
    if (msgs.length < 200) break;
  }
}

// Persist a fresh snapshot when folds made new state (debounced by apps.js).
// The memory scratchpad's store (apps/memory.js): the "memory" slot of the
// thread's state store, encrypted under the thread key — E2EE to exactly this
// DM's two participants. Same endpoint + versioning as the app snapshots
// above; a different slot, so the two never contend.
setMemoryStore({
  load: async (threadId) => {
    const key = threadKeys[threadId];
    if (!key) return null;
    const r = await fetch(
      `/api/threads/${encodeURIComponent(threadId)}/state?token=${encodeURIComponent(session.token)}&slot=memory`,
    );
    if (!r.ok) return null;
    const { blob, version } = await r.json();
    let memory = null;
    if (blob) {
      try {
        memory = await decrypt(key, blob);
      } catch {} // undecryptable → treat as empty (the panel starts fresh)
    }
    return { memory, version: version || 0 };
  },
  save: async (threadId, memory, version) => {
    const key = threadKeys[threadId];
    if (!key) throw new Error("no key");
    const blob = await encrypt(key, memory);
    const r = await fetch(`/api/threads/${encodeURIComponent(threadId)}/state`, {
      method: "PUT",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token, slot: "memory", blob, version: version || 0 }),
    });
    if (!r.ok) throw new Error(`save ${r.status}`);
    return (await r.json()).version || 0;
  },
});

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
// Lets /help list the bot's commands only where a bot can answer them (same gate
// as the "/" typeahead).
setThreadHasBot((id) => threadHasBot(id));
setThreadOwner((id) => threadApp[id] || null); // scopes local + default commands to an app's own thread
// Which threads can host shared app instances — gates "@here" and the typeahead's
// shared/personal hints to group chats.
setThreadIsGroup((id) => {
  const t = threads.find((x) => x.id === id);
  return !!t && t.kind === "group";
});
// Space info for Eleven's guided tour: the group name plus the optional
// administrator identity. The admin fields are member-gated, so read /api/group
// with our token; the tour degrades to just the name if it's unset or fails.
setSpaceInfo(async () => {
  try {
    const g = await (await fetch(`/api/group?token=${encodeURIComponent(session.token)}`)).json();
    if (g.sealed && sealedBranding) {
      return {
        name: sealedBranding.name || "",
        nameSet: true,
        adminName: sealedBranding.admin_name || "",
        adminEmail: sealedBranding.admin_email || "",
      };
    }
    return { name: g.name || "", nameSet: !!g.name_set, adminName: g.admin_name || "", adminEmail: g.admin_email || "" };
  } catch {
    return {};
  }
});
// The tour lives in your DM with Eleven: when "Show me around" is tapped elsewhere,
// find-or-create that DM, open it, and hand the tour a sink bound to it so the rest
// renders there. createThread dedupes DMs server-side, so this never spawns a
// second one. Null if there's no Eleven to DM → the tour just stays put.
setElevenTour(async () => {
  const eleven = roster.find((x) => x.is_agent && x.public_key && /eleven/i.test(x.label || ""));
  if (!eleven) return null;
  const dm = existingDM(eleven.user_id);
  const id = dm ? dm.id : await createThread([eleven.user_id], { group: false });
  if (!id) return null;
  if (!dm) {
    await loadThreads();
    renderThreadList();
  }
  await openThread(id);
  // notice: append a private tour step here. ask: send a real chat message as the
  // user, so Eleven's AI actually replies (the tour's "Tell me about Eleven" chip).
  return {
    notice: (spec) => appendNotice(id, spec),
    ask: (text) => sendChatText(id, text),
  };
});

// The setup conversation's host bridge (docs/conversational-onboarding.md): the
// script is a host-level feature like the tour, and these are the real-world
// capabilities it drives. Admin writes authenticate with the member's own device
// token — the server accepts it because their user holds the admin role.
const adminAuth = () => ({ Authorization: "Bearer " + session.token, "Content-Type": "application/json" });
// setGroup clears any field it isn't sent, so writes always carry the full
// current trio (name + admin name + contact email) with one field changed.
// Returns "ok" | "invalid" (the server rejected the value) | "error" (auth /
// network / anything else) — so the conversation can be honest about which.
async function saveGroupSettings(patch) {
  // Sealed instances never write plaintext branding (the endpoint 409s) —
  // the same edit re-seals the blob instead.
  if (serverBrandingSealed) return resealBranding(patch);
  try {
    const g = await (await fetch(`/api/group?token=${encodeURIComponent(session.token)}`)).json();
    const body = {
      name: g.name || "",
      admin_name: g.admin_name || "",
      admin_email: g.admin_email || "",
      ...patch,
    };
    const r = await fetch("/api/admin/group", { method: "POST", headers: adminAuth(), body: JSON.stringify(body) });
    if (r.ok && patch.name) document.title = patch.name; // header text updates on next load
    return r.ok ? "ok" : r.status === 400 ? "invalid" : "error";
  } catch {
    return "error";
  }
}
setSetupBridge({
  myName: () => session.name || "",
  setMyName: async (name) => {
    session.name = name.slice(0, 32);
    localStorage.setItem(SESSION_KEY, JSON.stringify(session));
    setCurrentUser(myUserId, session.name || "New member"); // emitted events carry the new name
    const me = document.getElementById("me-avatar");
    if (me) paintAvatar(me, session.name, () => avatarFor(myUserId));
    await publishMyLabel();
  },
  // ---- Moderation (issue #578): report queue + audit log ----
  // The Admin app is pure UI; everything key- or name-shaped happens here.
  // Each queue row's content blob is sealed to THIS admin's key — openSealed
  // with our private key is the only place it ever becomes words.
  reports: async () => {
    try {
      const r = await fetch("/api/admin/reports", { headers: adminAuth() });
      if (!r.ok) return null;
      const { reports } = await r.json();
      for (const rep of reports) {
        rep.reporter_name = rosterLabel(rep.reporter_id) || "A former member";
        rep.reported_name = rosterLabel(rep.reported_id) || "A former member";
        rep.resolved_name = rep.resolved_by ? rosterLabel(rep.resolved_by) || "an admin" : "";
        rep.thread_name = rep.thread_id ? threadName[rep.thread_id] || "" : "";
        rep.invited_by_name = rep.invited_by ? rosterLabel(rep.invited_by) || "a former member" : "";
        rep.reported_gone = !roster.some((x) => x.user_id === rep.reported_id);
        if (rep.blob && session.userPriv) {
          try {
            rep.content = await openSealed(rep.blob, session.userPriv);
          } catch {
            rep.content = null; // filed before I was admin — not sealed to me
          }
        }
        delete rep.blob;
      }
      return reports;
    } catch {
      return null;
    }
  },
  resolveReport: async (id, action) => {
    try {
      const r = await fetch(`/api/admin/reports/${encodeURIComponent(id)}/resolve`, {
        method: "POST",
        headers: adminAuth(),
        body: JSON.stringify({ action }),
      });
      return r.ok;
    } catch {
      return false;
    }
  },
  audit: async (before) => {
    try {
      const r = await fetch(`/api/admin/audit${before ? `?before=${encodeURIComponent(before)}` : ""}`, {
        headers: adminAuth(),
      });
      if (!r.ok) return null;
      const { entries } = await r.json();
      for (const e of entries) {
        e.actor_name = e.actor_id === "console" ? "Admin console" : rosterLabel(e.actor_id) || "A former admin";
        e.subject_name = e.subject_id ? rosterLabel(e.subject_id) || "a former member" : "";
      }
      return entries;
    } catch {
      return null;
    }
  },
  // Warn: the words travel as an ordinary E2EE DM from THIS admin with a
  // `warn` flag inside the ciphertext; the server records only that the rung
  // was used (the audit entry) — never what was said.
  warnUser: async (uid, text, reportId) => {
    try {
      const dm = existingDM(uid);
      const tid = dm ? dm.id : await createThread([uid], { group: false });
      if (!threadKeys[tid]) await loadThreads();
      const key = threadKeys[tid];
      if (!key || !ws || ws.readyState !== WebSocket.OPEN) return false;
      const payload = { name: session.name || "", uid: myUserId, ts: Date.now(), text, warn: true };
      const blob = await encrypt(key, payload);
      ws.send(JSON.stringify({ type: "msg", thread_id: tid, blob }));
      const r = await fetch("/api/admin/warn", {
        method: "POST",
        headers: adminAuth(),
        body: JSON.stringify({ user_id: uid, report_id: reportId || "" }),
      });
      return r.ok;
    } catch {
      return false;
    }
  },
  banFromSpace: async (uid) => {
    try {
      const r = await fetch(`/api/admin/users/${encodeURIComponent(uid)}/ban`, {
        method: "POST",
        headers: adminAuth(),
      });
      if (r.ok) await loadRoster();
      return r.ok;
    } catch {
      return false;
    }
  },
  removeFromSpace: async (uid) => {
    try {
      const r = await fetch(`/api/admin/users/${encodeURIComponent(uid)}/remove`, {
        method: "POST",
        headers: adminAuth(),
      });
      if (r.ok) await loadRoster();
      return r.ok;
    } catch {
      return false;
    }
  },
  removeFromThread: async (threadId, uid) => {
    try {
      const r = await fetch(`/api/threads/${encodeURIComponent(threadId)}/remove`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: session.token, user_id: uid }),
      });
      return r.ok;
    } catch {
      return false;
    }
  },
  // The demote rung (the access-levels tie-in): which levels the member
  // holds, and taking one away. Level names are policy every member already
  // sees via /api/tiers — no new disclosure.
  memberLevels: async (uid) => {
    await loadTiers();
    return tiers.filter((tt) => (tt.members || []).includes(uid)).map((tt) => ({ id: tt.id, name: tt.name }));
  },
  removeFromLevel: async (tierId, uid) => {
    try {
      const r = await fetch(`/api/tiers/${encodeURIComponent(tierId)}/remove`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: session.token, user_id: uid }),
      });
      return r.ok;
    } catch {
      return false;
    }
  },
  setGroupName: (name) => saveGroupSettings({ name }),
  setContactEmail: (email) => saveGroupSettings({ admin_email: email }),
  // The admin panel saves name + contact together (one Save for the section);
  // the description rides along to its own endpoint (also fed by the /admin
  // console and the About-this-space sheet). Omitting it leaves it unchanged.
  saveSpace: async ({ name, email, description }) => {
    // Sealed: one re-seal carries the whole set — there is no separate
    // plaintext description endpoint to hit (it 409s while sealed).
    if (serverBrandingSealed) {
      const patch = { name, admin_email: email };
      if (description !== undefined) patch.description = description;
      return resealBranding(patch);
    }
    const r = await saveGroupSettings({ name, admin_email: email });
    if (description === undefined) return r;
    try {
      const d = await fetch("/api/group-description", {
        method: "POST",
        headers: adminAuth(),
        body: JSON.stringify({ description }),
      });
      if (r !== "ok") return r; // the trio's failure is the headline
      return d.ok ? "ok" : d.status === 400 ? "invalid" : "error";
    } catch {
      return "error";
    }
  },
  // Adopt a photo the admin just SENT in the chat as the server photo: fetch +
  // decrypt the attachment (it's an ordinary E2E blob) straight to bytes — NOT
  // via an object URL; the page CSP's connect-src 'self' blocks fetch(blob:) —
  // then re-post to the plaintext branding endpoint, deliberately so; the
  // server photo must render where no key exists yet (join/welcome cards).
  // `alt` (the text typed alongside the photo) rides as the photo's alt text.
  adoptServerPhoto: async (threadId, att, alt) => {
    try {
      const plain = await loadBlobBytes(att.id, threadId);
      if (!plain) return false;
      const { bytes } = await processImage(new Blob([plain], { type: att.type || "image/jpeg" }), 400);
      // Sealed: the plaintext endpoint 409s — the photo rides a re-seal instead.
      if (serverBrandingSealed) return sealServerPhoto(bytes, "image/jpeg", alt);
      const r = await fetch("/api/admin/server-avatar?alt=" + encodeURIComponent(alt || ""), {
        method: "POST",
        headers: { Authorization: "Bearer " + session.token },
        body: bytes,
      });
      return r.ok;
    } catch {
      return false;
    }
  },
  // The server photo is plaintext branding by design (it must render where no
  // key exists yet — the join/welcome cards). Same downscale as the admin
  // console. `alt` accompanies the upload so a photo change never silently
  // wipes the stored alt text (the server resets it on every upload).
  pickServerPhoto: (alt) =>
    new Promise((resolve) => {
      const input = document.createElement("input");
      input.type = "file";
      input.accept = "image/*";
      input.onchange = async () => {
        const f = input.files[0];
        if (!f) return resolve(false);
        try {
          const { bytes } = await processImage(f, 400);
          // Sealed: the plaintext endpoint 409s — the photo rides a re-seal instead.
          if (serverBrandingSealed) return resolve(await sealServerPhoto(bytes, "image/jpeg", alt));
          const r = await fetch("/api/admin/server-avatar?alt=" + encodeURIComponent(alt || ""), {
            method: "POST",
            headers: { Authorization: "Bearer " + session.token },
            body: bytes,
          });
          resolve(r.ok);
        } catch {
          resolve(false);
        }
      };
      input.oncancel = () => resolve(false);
      input.click();
    }),
  setUserInvites: async (on) => {
    try {
      return (await fetch("/api/admin/settings", { method: "POST", headers: adminAuth(), body: JSON.stringify({ user_invites: on }) })).ok;
    } catch {
      return false;
    }
  },
  // The setup extras steps write the feature gates ("ai" | "bots" | "apps" →
  // ai_enabled etc., #712). The whitelist keeps the flow data from naming an
  // arbitrary settings key.
  setFeature: async (key, on) => {
    if (!["ai", "bots", "apps"].includes(key)) return false;
    try {
      return (await fetch("/api/admin/settings", { method: "POST", headers: adminAuth(), body: JSON.stringify({ [`${key}_enabled`]: !!on }) })).ok;
    } catch {
      return false;
    }
  },
  markSetupComplete: async () => {
    try {
      return (await fetch("/api/admin/settings", { method: "POST", headers: adminAuth(), body: JSON.stringify({ setup_complete: true }) })).ok;
    } catch {
      return false;
    }
  },
  savePasskey: () => launchEnrol(session),
  enrolled: () => isEnrolled(),
  // Did this person arrive via their Eleven sign-in page (create-a-space)? Set
  // by join.js from the link's ?src=home; steers the key step's copy only.
  fromHome: () => {
    try { return localStorage.getItem("lchat_from_home") === "1"; } catch { return false; }
  },
  // Skipping the key ceremony starts the banner's escalating reminder schedule
  // (24h → 72h → 1w) instead of an immediate contradiction of the conversation.
  deferBackupReminders: () => deferBackupNudges(),
  // A joiner's profile photo, sent through the chat (an ordinary E2E
  // attachment): decrypt, then re-encrypt under the INSTANCE key as their
  // avatar — unlike the server photo, it never leaves the encryption.
  adoptProfilePhoto: async (threadId, att, alt) => {
    if (!instanceKey) return "nokey"; // still waiting on the space key — not a bad photo
    try {
      const plain = await loadBlobBytes(att.id, threadId);
      if (!plain) return false;
      await uploadAvatar(new Blob([plain], { type: att.type || "image/jpeg" }), (alt || "").trim());
      return true;
    } catch {
      return false;
    }
  },
  // The freshly-adopted profile photo, decrypted, for the welcome preview
  // (cache-busted: it was uploaded moments ago).
  myAvatarURL: async () => {
    delete avatarURLs[myUserId];
    return avatarFor(myUserId);
  },
  // The welcome conversation finished (or was completed enough) — stop
  // re-opening it on every load.
  markWelcomeDone: () => localStorage.removeItem("lchat_welcome_pending"),
  // ---- the Admin app's reads/writes (role-gated server-side either way) ----
  // Sealed branding (docs/no-plaintext.md): the Admin app's toggle. State is
  // read live so the panel reflects a seal done in another tab.
  brandingSealed: async () => {
    try {
      const g = await (await fetch(`/api/group?token=${encodeURIComponent(session.token)}`)).json();
      return !!g.sealed;
    } catch {
      return serverBrandingSealed;
    }
  },
  brandingSeal: () => sealBrandingNow(),
  brandingUnseal: () => unsealBrandingNow(),
  // A displayable space-photo URL: the plaintext endpoint normally, a
  // decrypted object URL while sealed (raw /api/server-avatar would be
  // ciphertext — a broken <img>). Null when sealed with no openable photo.
  serverAvatarURL: async () =>
    serverBrandingSealed ? sealedServerAvatarURL() : "/api/server-avatar?t=" + Date.now(),
  isAdmin: async () => {
    try {
      const me = await (await fetch(`/api/me?token=${encodeURIComponent(session.token)}`)).json();
      return me.role === "admin";
    } catch {
      return false;
    }
  },
  // The embedded release notes (changelog), oldest-first as the server stores
  // them — the Admin app posts new ones into its update stream (admin.note).
  // Non-secret, non-user-content (ships in the binary, announced publicly —
  // branding-class), so it reads in the clear; the app just needs the session
  // token to fetch it (it holds none of its own). Returns [] on any failure.
  changelog: async () => {
    try {
      const r = await fetch(`/api/changelog?token=${encodeURIComponent(session.token)}`);
      if (!r.ok) return [];
      const j = await r.json();
      return Array.isArray(j.entries) ? j.entries : [];
    } catch {
      return [];
    }
  },
  groupInfo: async () => {
    try {
      const [g, s] = await Promise.all([
        fetch(`/api/group?token=${encodeURIComponent(session.token)}`).then((r) => r.json()),
        fetch("/api/admin/settings", { headers: adminAuth() }).then((r) => r.json()),
      ]);
      // Sealed: the readable set lives in the decrypted blob, not on the wire.
      if (g.sealed && sealedBranding) {
        g.name = sealedBranding.name || "";
        g.name_set = true;
        g.admin_email = sealedBranding.admin_email || "";
        g.description = sealedBranding.description || "";
        g.avatar_alt = sealedBranding.avatar_alt || "";
      }
      return {
        name: g.name || "",
        nameSet: !!g.name_set,
        email: g.admin_email || "",
        description: g.description || "",
        avatar: !!g.avatar,
        avatarAlt: g.avatar_alt || "",
        userInvites: !!s.user_invites,
        // Feature gates (default on — a missing field is an older server).
        aiEnabled: s.ai_enabled !== false,
        botsEnabled: s.bots_enabled !== false,
        appsEnabled: s.apps_enabled !== false,
        updateAuto: !!s.update_auto,
        updateDownload: !!s.update_download,
        updateChannel: s.update_channel || "stable",
        updatePin: s.update_pin || "",
        updateMajor: s.update_major || "",
        update: s.update || {},
      };
    } catch {
      return null;
    }
  },
  // Feature gates — a partial update; pass only the flipped flag
  // (ai_enabled / bots_enabled / apps_enabled). Same settings path as
  // setUserInvites; the picker/palette gates read it on the next page load.
  setFeatures: async (patch) => {
    try {
      return (await fetch("/api/admin/settings", { method: "POST", headers: adminAuth(), body: JSON.stringify(patch) })).ok;
    } catch {
      return false;
    }
  },
  // Auto-update prefs — a partial update; pass only the changed field
  // (update_auto / update_download / update_channel / update_pin /
  // update_major).
  setUpdatePrefs: async (patch) => {
    try {
      return (await fetch("/api/admin/settings", { method: "POST", headers: adminAuth(), body: JSON.stringify(patch) })).ok;
    } catch {
      return false;
    }
  },
  // Edit the photo's alt text without re-uploading the image.
  setAvatarAlt: async (alt) => {
    try {
      return (await fetch("/api/admin/settings", { method: "POST", headers: adminAuth(), body: JSON.stringify({ avatar_alt: alt }) })).ok;
    } catch {
      return false;
    }
  },
  removeServerPhoto: async () => {
    try {
      return (await fetch("/api/admin/server-avatar", { method: "DELETE", headers: adminAuth() })).ok;
    } catch {
      return false;
    }
  },
  // ---- Access levels (tiers) — the Admin app's management surface ---------
  // All crypto stays here in the shell: the app sees plain rows and verbs.
  tiers: async () => {
    await loadTiers();
    return tiers;
  },
  // Joined people for the level editor (agents excluded on purpose: adding a
  // bot to a level would widen what its sidecar can read — bot access stays a
  // deliberate per-thread choice, docs/bots.md).
  levelMembers: () =>
    roster
      .filter((e) => e.public_key && !e.is_agent)
      .map((e) => ({
        user_id: e.user_id,
        // Labels decrypt under the instance key and can be momentarily (or
        // legitimately) empty — a naked checkbox is not a member row. Name
        // yourself properly; strangers get an honest placeholder.
        label:
          e.user_id === myUserId
            ? `${e.label || session.name || "You"} (you)`
            : e.label || "Unnamed member",
      })),
  createTier: async (name) => {
    try {
      const r = await fetch("/api/tiers", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: session.token, name }),
      });
      if (!r.ok) return null;
      return (await r.json()).id || null;
    } catch {
      return null;
    }
  },
  // Returns the HTTP status (200 ok, 409 = still gating groups) so the Admin
  // app can say WHY a delete was refused instead of a generic failure.
  deleteTier: async (id) => {
    try {
      const r = await fetch(`/api/tiers/${encodeURIComponent(id)}`, {
        method: "DELETE",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: session.token }),
      });
      return r.status;
    } catch {
      return 0;
    }
  },
  // Set a level's membership to exactly memberIds: assign the missing, remove
  // the dropped, then get keys to whoever this client can reach (minting on
  // first use — see ensureTierKeys for the no-copy-for-curators rule).
  // Admin sets a level's visibility policy: "shown" | "hidden" | "user".
  setTierPolicy: async (id, policy) => {
    try {
      const r = await fetch(`/api/tiers/${encodeURIComponent(id)}/policy`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: session.token, policy }),
      });
      return r.ok;
    } catch {
      return false;
    }
  },
  // Paid access levels (admin): whether payments are set up for this space,
  // set/clear a level's price, and link the Stripe account.
  billingStatus: async () => {
    try {
      return await (await fetch(`/api/admin/billing?token=${encodeURIComponent(session.token)}`)).json();
    } catch {
      return { platform: false, available: false, account: false };
    }
  },
  setTierPrice: async (id, price) => {
    try {
      return (
        await fetch(`/api/tiers/${encodeURIComponent(id)}/price`, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ token: session.token, ...price }),
        })
      ).ok;
    } catch {
      return false;
    }
  },
  setBillingAccount: async (account) => {
    try {
      return (
        await fetch("/api/admin/billing/account", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ token: session.token, account }),
        })
      ).ok;
    } catch {
      return false;
    }
  },
  // A member's own show/hide for a level (honoured only under the "user" policy).
  setTierShown: async (id, show) => {
    try {
      const r = await fetch(`/api/tiers/${encodeURIComponent(id)}/show`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: session.token, show }),
      });
      return r.ok;
    } catch {
      return false;
    }
  },
  setTierMembers: async (id, memberIds) => {
    try {
      await loadTiers();
      const level = tiers.find((t) => t.id === id);
      if (!level) return false;
      const want = new Set(memberIds);
      const post = (path, body) =>
        fetch(path, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ token: session.token, ...body }),
        });
      for (const uid of level.members || []) {
        if (!want.has(uid)) await post(`/api/tiers/${encodeURIComponent(id)}/remove`, { user_id: uid });
      }
      for (const uid of want) {
        if (!(level.members || []).includes(uid)) {
          await post(`/api/tiers/${encodeURIComponent(id)}/members`, { user_id: uid });
        }
      }
      await ensureTierKeys(id);
      await loadTiers();
      return true;
    } catch {
      return false;
    }
  },
  // Create an admin-granting invite. The claimer can either join as a new
  // member or claim it on their existing account to get promoted to admin.
  // Returns {link} or null on failure.
  createAdminInvite: async () => {
    try {
      const { randomSecret, deriveInvite } = await import("/static/crypto.js");
      const { buildInviteFragment } = await import("/static/invite.js");
      const T = randomSecret();
      const { id, claimHash } = await deriveInvite(T);
      const res = await fetch("/api/admin/key-invites", {
        method: "POST",
        headers: adminAuth(),
        body: JSON.stringify({
          label: "",
          user_id: "",
          id,
          wrapped: "",
          claim_hash: claimHash,
          agent: false,
          grants_admin: true,
        }),
      });
      if (!res.ok) return null;
      const data = await res.json();
      if (!data.ok) return null;
      const frag = buildInviteFragment(T, "", brandingB || "");
      return { link: `${location.origin}/join/join#${frag}` };
    } catch {
      return null;
    }
  },
});

// First run: the instance's admin lands in a conversation with Eleven that walks
// setup (name, space name, email, photo, invites, the key backup) — chat-first,
// no /admin. Gated server-side by role + the setup_complete flag, so it appears
// for exactly one person, until finished.
async function maybeStartSetup(mePromise) {
  const me = await mePromise;
  const setupActive = !!me && me.role === "admin" && !me.setup_complete;
  // The sidebar backup nudge defers to Eleven's conversations entirely (setup
  // AND the joiner welcome — one voice); afterwards it renders on its normal
  // rules, which include the escalating 24h/72h/1w schedule a skip starts.
  initBackupBanner(session, { suppress: setupActive || !!welcomePending() });
  if (!setupActive) return;
  try {
    // One Eleven: an admin arriving where a live agent Eleven already exists
    // (a space with its sidecar up before setup) gets the setup conversation
    // in ITS DM, exactly like the joiner welcome. The keyless app-thread
    // fallback stays the norm for fresh instances (no sidecar at setup time).
    const agent = liveElevenAgent();
    let live = null;
    let id;
    if (agent) {
      id = await createThread([agent.user_id], { group: false }); // dedupes to the existing DM
      if (!id) return;
      await loadThreads();
      await seedAppState(id); // setup.step resume state (typed events)
      live = {
        said: (key) => scriptedSaid(id, key),
        post: (text, key) => sendScriptedBubble(id, text, key),
        flowState: (active) => sendTypedPayload(id, { type: "flow.state", active: !!active }),
      };
      await openThreadById(id);
    } else {
      id = await resolveAppThread("setup");
      if (!id) return;
      appThreadView[id] = "chat"; // the conversation IS the surface (Interface is a progress card)
      await openThread(id);
    }
    // Notices pin the feed themselves (addLocalNotice arms pinNext); the typing
    // row needs the same nudge so the beat is visible before the reply lands.
    const pinFeed = () =>
      requestAnimationFrame(() => {
        const feed = document.querySelector(".chatapp-feed");
        if (feed) feedGlideToBottom(feed); // intent-aware: follow checks stay true mid-glide
      });
    startSetup({
      threadId: id,
      live,
      openQuickForm: () => openSetupQuickForm(id),
      typing: (on) => {
        setNoticeTyping(id, "Eleven", on);
        if (on) pinFeed();
      },
      respond: (spec) => appendNotice(id, spec),
    });
  } catch {}
}

// The joiner's marker, written by the join page when a fresh person claims an
// invite (chat-first, nameless — Eleven asks). Carries the inviter's suggested
// name; cleared by markWelcomeDone when the conversation completes.
function welcomePending() {
  try {
    return JSON.parse(localStorage.getItem("lchat_welcome_pending") || "null");
  } catch {
    return null;
  }
}

// A freshly-joined member's first load: open Eleven's welcome conversation
// before the reveal (the joiner mirror of maybeStartSetup). Runs until the
// conversation completes; each load resumes past the answered steps.
// ---- one Eleven: the scripted flows and the live agent share a thread -------

// sendScriptedBubble posts a scripted line as an ORDINARY chat message
// authored "Eleven" — uid-less, so every client (native included) renders it
// as the bot's bubble, and the sidecar's agent-name rule keeps the real
// Eleven from replying to its own scripted half. `key` rides inside the
// payload for resume dedup (scriptedSaid). Returns whether the frame sent.
async function sendScriptedBubble(threadId, text, key) {
  const tkey = threadKeys[threadId];
  if (!tkey || !ws || ws.readyState !== WebSocket.OPEN) return false;
  const blob = await encrypt(tkey, { name: "Eleven", text, ts: Date.now(), key });
  ws.send(JSON.stringify({ type: "msg", thread_id: threadId, blob }));
  return true;
}

// sendTypedPayload posts a typed (non-chat) protocol payload into a thread —
// the flow.state mute handshake rides this.
async function sendTypedPayload(threadId, payload) {
  const tkey = threadKeys[threadId];
  if (!tkey || !ws || ws.readyState !== WebSocket.OPEN) return false;
  const blob = await encrypt(tkey, { ...payload, ts: Date.now() });
  ws.send(JSON.stringify({ type: "msg", thread_id: threadId, blob }));
  return true;
}

// scriptedSaid: is a scripted line (by dedup key) already in the thread's
// transcript? Reads the chat app's folded state, which the open feed keeps.
function scriptedSaid(threadId, key) {
  const st = appStateFor(threadId, "chat");
  return !!(st && st.msgs && st.msgs.some((m) => m.raw && m.raw.key === key && m.name === "Eleven"));
}

// liveElevenAgent: the roster's real agent Eleven, if one exists (with a key,
// so a DM can be wrapped to it). The signal that flows should run in ITS DM.
function liveElevenAgent() {
  return roster.find((e) => e.is_agent && e.public_key && /^eleven$/i.test(e.label || "")) || null;
}

async function maybeStartWelcome() {
  const pending = welcomePending();
  if (!pending) return; // the marker is set only by a SUCCESSFUL member-invite
  // claim (join.js clears it on failure), and cleared at stepFinish — so a stale
  // one can't hijack an add-device sign-in (that path never sets it).
  try {
    // One Eleven: with a real agent Eleven on the roster, the welcome runs in
    // ITS DM — the scripted floor and the AI ceiling in one thread. The
    // app-thread fallback below stays for instances with no sidecar (a fresh
    // space must onboard with no bot and no key — docs/conversation-scripts.md).
    const agent = liveElevenAgent();
    let live = null;
    let id;
    if (agent) {
      id = await createThread([agent.user_id], { group: false }); // dedupes to the existing DM
      if (!id) return;
      await loadThreads();
      await seedAppState(id); // welcome.step resume state (typed events)
      live = {
        said: (key) => scriptedSaid(id, key),
        post: (text, key) => sendScriptedBubble(id, text, key),
        // The mute handshake: the sidecar brain holds its tongue while the
        // script has the floor (runtime.go handleTyped "flow.state").
        flowState: (active) => sendTypedPayload(id, { type: "flow.state", active: !!active }),
      };
      await openThreadById(id);
    } else {
      id = await resolveAppThread("welcome");
      if (!id) return;
      await openThread(id);
    }
    const pinFeed = () =>
      requestAnimationFrame(() => {
        const feed = document.querySelector(".chatapp-feed");
        if (feed) feedGlideToBottom(feed); // intent-aware: follow checks stay true mid-glide
      });
    // The greeting names who runs the space AND who invited them — both are
    // encrypted labels, so they need the instance key: a fresh joiner's key
    // grant usually lands within a couple of seconds of the boot-time nudge.
    // Wait briefly rather than open with "one of its members" when we're
    // about to know better. (Everything label-derived reads AFTER this.)
    for (let i = 0; i < 12 && !instanceKey; i++) await new Promise((r) => setTimeout(r, 250));
    if (instanceKey) await decryptRosterLabels();
    // The DM the invite created (captured before renderApp consumed its
    // marker): its other member is the inviter, for the greeting and the
    // "Say hi" chip.
    let inviterName = "";
    let openPendingThread = null;
    // The captured marker survives one load only — on a mid-welcome reload,
    // fall back to the joiner's (sole) person-DM, which is the same thread.
    const isAgentUid = (uid) => {
      const e = roster.find((x) => x.user_id === uid);
      return !!(e && e.is_agent);
    };
    const dm =
      (pendingJoinThread && threads.find((t) => t.id === pendingJoinThread)) ||
      threads.find(
        (t) =>
          t.kind === "dm" &&
          !threadApp[t.id] &&
          // The inviter is a PERSON — the live Eleven DM (one-Eleven mode)
          // must never be mistaken for the invite's pending thread.
          (t.members || []).some((uid) => uid !== myUserId && !isAgentUid(uid)),
      );
    if (dm) {
      const other = (dm.members || []).find((uid) => uid !== myUserId);
      const entry = other && roster.find((x) => x.user_id === other);
      inviterName = (entry && entry.label) || "";
      const dmId = dm.id;
      openPendingThread = async () => {
        await openThreadById(dmId);
        // They tapped "Say hi" — put the cursor where the hi goes.
        requestAnimationFrame(() => {
          const ta = document.querySelector(".chatapp-root .composer .composer-input");
          if (ta) ta.focus();
        });
      };
    }
    const adminEntry = roster.find((e) => !e.is_agent && e.role === "admin");
    // Open groups: Eleven's finish mentions the directory when there's
    // something this member could actually join — existence only, never names
    // (a locked level's name stays sealed by design). Joined rows don't count:
    // default-join groups are already in the sidebar.
    let openGroups = false;
    try {
      const r = await (await fetch(`/api/threads/open?token=${encodeURIComponent(session.token)}`)).json();
      openGroups = (r.threads || []).some((t) => !t.joined && (!t.open_tier || t.eligible));
    } catch {}
    startWelcome({
      threadId: id,
      live,
      suggested: (pending.suggested || "").slice(0, 32),
      inviterName,
      adminName: (adminEntry && adminEntry.label) || "",
      openPendingThread,
      openGroups,
      openDiscover: () => showDiscover(),
      openQuickForm: () => openWelcomeQuickForm(id, (pending.suggested || "").slice(0, 32)),
      typing: (on) => {
        setNoticeTyping(id, "Eleven", on);
        if (on) pinFeed();
      },
      respond: (spec) => appendNotice(id, spec),
    });
  } catch {}
}

// ---- the quick forms ("Fill in a form instead") ------------------------------
// The onboarding conversations' fast path: one modal form with every question
// at once, ending in the same Sign in. Submitting FAST-FILLS the flow's own
// records — the same bridge verbs and the same step records (labels verbatim —
// planQuickForm) the conversational path would produce — so the flow's resume
// machinery does the rest: after the sign-in ceremony the run re-enters, skips
// the answered steps, and settles through the access/keys step like any other
// return leg. Escape/Cancel closes without touching the conversation.

// One labelled text field (the shared .eleven-input surface).
function quickFormField(parent, { id, label, value = "", hint = "", maxLength, type = "text" }) {
  const lab = document.createElement("label");
  lab.className = "qf-label";
  lab.htmlFor = id;
  lab.textContent = label;
  const input = document.createElement("input");
  input.id = id;
  input.type = type;
  input.className = "eleven-input sheet-input";
  input.value = value;
  if (hint) input.placeholder = hint;
  if (maxLength) input.maxLength = maxLength;
  parent.append(lab, input);
  return input;
}

// One toggle row (the shared .opt-row recipe: the what, then the so-what).
function quickFormToggle(parent, { id, label, desc = "", checked = true }) {
  const row = document.createElement("label");
  row.className = "opt-row";
  const cb = document.createElement("input");
  cb.type = "checkbox";
  cb.id = id;
  cb.checked = checked;
  const txt = document.createElement("span");
  txt.textContent = label;
  if (desc) {
    const d = document.createElement("span");
    d.className = "opt-desc";
    d.textContent = desc;
    txt.appendChild(d);
  }
  row.append(cb, txt);
  parent.appendChild(row);
  return cb;
}

// The shared sheet skeleton: title, caller-filled body, an inline error line
// (inline, occupying layout — never a floating toast), then Sign in / Cancel.
function quickFormSheet(title) {
  const backdrop = modal();
  const card = backdrop.querySelector(".sheet");
  const head = document.createElement("div");
  head.className = "sheet-head";
  const h = document.createElement("h2");
  h.textContent = title;
  head.appendChild(h);
  card.appendChild(head);
  const error = document.createElement("p");
  error.className = "qf-error";
  error.setAttribute("role", "alert"); // announced when the text lands
  error.hidden = true;
  const row = document.createElement("div");
  row.className = "row";
  const submit = document.createElement("button");
  submit.textContent = "Sign in";
  const cancel = document.createElement("button");
  cancel.className = "secondary";
  cancel.textContent = "Cancel";
  cancel.onclick = () => backdrop.remove(); // the conversation stays untouched
  row.append(submit, cancel);
  return {
    backdrop,
    card,
    submit,
    // Appended by the caller once its fields are in, keeping field → error →
    // buttons in reading (and tab) order.
    finish: () => card.append(error, row),
    setError: (msg) => {
      error.textContent = msg;
      error.hidden = !msg;
    },
  };
}

// Run the plan: verbs through the SAME setup bridge the conversation uses
// (only the flow's own `on`-branched verbs — group name, email — can push
// back), then the step records, then the sign-in hand-off. Returns null on
// success or the inline error message to show.
async function submitQuickForm(kind, threadId, values, backdrop) {
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  const plan = planQuickForm(kind, values);
  const bridge = setupBridge();
  for (const v of plan.verbs) {
    let r;
    try {
      r = await bridge[v.verb](...v.args);
    } catch {
      r = "error";
    }
    // The two verbs the conversation branches on push back here the same way
    // (setup.flow.js `on.invalid`); the rest are fire-and-forget, as in the flow.
    if (v.verb === "setGroupName" && r !== "ok") {
      return r === "invalid"
        ? "That space name didn't stick — it needs to be 1–60 characters."
        : "Something went wrong saving the space name — try again in a moment.";
    }
    if (v.verb === "setContactEmail" && r !== "ok") {
      return r === "invalid"
        ? "That doesn't look like an email address — fix it, or leave it empty."
        : "Something went wrong saving the email — try again in a moment.";
    }
  }
  // The records, through the same emit path as io.record — skipping steps the
  // conversation already recorded (the flow never re-records a done step).
  const type = kind + ".step";
  const stepDone = (step) => {
    const st = appStateFor(threadId, kind);
    return !!(st && st.steps && st.steps[step] && st.steps[step].done);
  };
  const records = plan.records.filter((r) => !stepDone(r.step));
  for (const r of records) {
    // Same send-retry discipline as makeSay: the socket may still be connecting.
    let sent = false;
    for (let i = 0; i < 12 && !sent; i++) {
      sent = await emitAppEvent(threadId, { type, step: r.step, label: r.label, value: r.value });
      if (!sent) await sleep(150);
    }
    if (!sent) return "Couldn't save that — check your connection and try again.";
  }
  // Records travel over the WebSocket: wait for the echoes to fold into the
  // app state BEFORE the sign-in navigation, or a same-tab redirect can outrun
  // them and lose the fast-fill (capped — a lost echo mustn't wedge the form).
  for (let i = 0; i < 20 && !records.every((r) => stepDone(r.step)); i++) await sleep(100);
  backdrop.remove();
  // Stay-put contexts (the native wrapper, an installed PWA) run the ceremony
  // elsewhere and keep this page alive — reload it shortly after: the live
  // flow engine is parked mid-step (its armed ask and settle belong to the
  // step the form just answered), so a resume over the fast-filled records is
  // the one honest re-entry. The reloaded flow skips the answered steps and
  // sits on the sign-in step, whose settle poll (plus the enrolment completion
  // poller) finishes the job when the ceremony completes. Same-tab contexts
  // navigate away inside savePasskey — the pagehide guard keeps this timer
  // from firing under them.
  let left = false;
  addEventListener("pagehide", () => (left = true), { once: true });
  setTimeout(() => {
    if (!left && document.visibilityState === "visible") location.reload();
  }, 1200);
  bridge.savePasskey();
  return null;
}

// The joiner's quick form: just the name, then Sign in.
function openWelcomeQuickForm(threadId, suggested) {
  const sheet = quickFormSheet("Introduce yourself");
  const name = quickFormField(sheet.card, {
    id: "qf-name",
    label: "Your name",
    value: suggested || "",
    hint: "e.g. Finn Wolfhard",
    maxLength: 32,
  });
  const note = document.createElement("p");
  note.className = "sub qf-note";
  note.textContent = "You'll be brought straight back here.";
  sheet.card.appendChild(note);
  sheet.finish();
  sheet.submit.onclick = async () => {
    if (!name.value.trim()) {
      sheet.setError("Add your name to continue.");
      name.focus();
      return;
    }
    sheet.submit.disabled = true;
    const err = await submitQuickForm("welcome", threadId, { name: name.value }, sheet.backdrop);
    if (err) {
      sheet.setError(err);
      sheet.submit.disabled = false;
    }
  };
}

// The admin's quick form: the whole setup at once, then Sign in.
async function openSetupQuickForm(threadId) {
  // The current space name first (the flow's "Keep" affordance becomes a prefill).
  const space = await spaceInfo();
  const sheet = quickFormSheet("Set up your space");
  const name = quickFormField(sheet.card, {
    id: "qf-name",
    label: "Your name",
    value: session.name || "",
    hint: "e.g. Finn Wolfhard",
    maxLength: 32,
  });
  const spaceName = quickFormField(sheet.card, {
    id: "qf-space",
    label: "Space name",
    value: space && space.nameSet ? space.name || "" : "",
    hint: "e.g. The Book Club",
    maxLength: 60,
  });
  const email = quickFormField(sheet.card, {
    id: "qf-email",
    label: "Contact email (optional)",
    hint: "e.g. finn@example.com",
    type: "email",
  });
  const invites = quickFormToggle(sheet.card, {
    id: "qf-invites",
    label: "Members can invite people",
    desc: "Otherwise, new faces only arrive through you.",
  });
  const extras = document.createElement("div");
  extras.setAttribute("role", "group");
  extras.setAttribute("aria-labelledby", "qf-extras-label");
  const gh = document.createElement("p");
  gh.id = "qf-extras-label";
  gh.className = "qf-label";
  gh.textContent = "Extras";
  extras.appendChild(gh);
  const bots = quickFormToggle(extras, {
    id: "qf-bots",
    label: "Bots",
    desc: "Everything essential works with these off — change your mind anytime in Admin.",
  });
  const apps = quickFormToggle(extras, { id: "qf-apps", label: "Apps" });
  // AI is opt-IN — unticked by default, with the honest note (mirrors the
  // conversation's dedicated ai-optin step; docs/ai-provisioning.md).
  const ai = quickFormToggle(extras, {
    id: "qf-ai",
    label: "AI — bring Eleven in",
    desc:
      "Eleven's AI runs on Eleven Messenger's machines and can read the chats it's invited to — that's what lets it help. It never sees chats it isn't in.",
    checked: false,
  });
  sheet.card.appendChild(extras);
  sheet.finish();
  sheet.submit.onclick = async () => {
    if (!name.value.trim()) {
      sheet.setError("Add your name to continue.");
      name.focus();
      return;
    }
    if (!spaceName.value.trim()) {
      sheet.setError("Give your space a name to continue.");
      spaceName.focus();
      return;
    }
    sheet.submit.disabled = true;
    const err = await submitQuickForm(
      "setup",
      threadId,
      {
        name: name.value,
        spaceName: spaceName.value,
        email: email.value,
        invites: invites.checked,
        ai: ai.checked,
        bots: bots.checked,
        apps: apps.checked,
      },
      sheet.backdrop,
    );
    if (err) {
      sheet.setError(err);
      sheet.submit.disabled = false;
    }
  };
}

// Send a normal chat message (name + text) into a thread, as if typed. Same
// envelope + encryption as the composer and the app-event transport; used by the
// tour to ask Eleven a question on the member's behalf.
async function sendChatText(threadId, text) {
  const key = threadKeys[threadId];
  if (!key || !ws || ws.readyState !== WebSocket.OPEN) return false;
  const payload = { name: session.name || "New member", text, ts: Date.now() };
  if (myUserId) payload.uid = myUserId;
  const blob = await encrypt(key, payload);
  ws.send(JSON.stringify({ type: "msg", thread_id: threadId, blob }));
  return true;
}

// Blobs we've sent over the socket and are waiting to see echoed back, keyed by
// the exact blob string → a resolver. The server stores a message before it
// broadcasts (hub.go), so the echo is proof of a durable write; announceLeave uses
// this to land the "X left" line before /leave drops our membership.
const pendingSends = new Map();

// Send a message and resolve once the server echoes it back (durably stored) — or
// after a timeout, so a WS hiccup can never hang the caller.
function sendAndConfirm(threadId, blob) {
  return new Promise((resolve) => {
    let done = false;
    const finish = () => {
      if (done) return;
      done = true;
      pendingSends.delete(blob);
      resolve();
    };
    pendingSends.set(blob, finish);
    setTimeout(finish, 2000);
    try {
      ws.send(JSON.stringify({ type: "msg", thread_id: threadId, blob }));
    } catch {
      finish(); // socket died mid-send — resolve now, don't leak the pending entry
    }
  });
}

// Announce that people were just added to a group: a centered .chatapp-action
// line, sent as a normal thread-key-encrypted message so it persists in history
// and renders for every member (including the newcomers, from stored history on
// their first load) — the server never sees the names. We send the added members'
// user *ids* (plus our own), not baked names, so each recipient renders the line
// from their own point of view — "Paul added you and Bob" (membershipLine, applied
// at fold time). The baked `text` is a fallback for surfaces that don't run that
// rewrite (native clients, the sidebar preview, push). The `action` flag routes it
// through the action-line path in apps/chat.js rather than rendering as a bubble.
// Apply a membership announcement's roster delta to the thread's member list,
// so counts and member-derived UI (e.g. an open group's intro "N people here")
// update the moment someone joins/leaves — not only on the next full load. The
// server reconciles authoritatively on the next loadThreads; this just keeps
// the live view honest in between. Returns true if anything changed.
function applyMembershipDelta(threadId, payload) {
  const t = threads.find((x) => x.id === threadId);
  if (!t || !payload) return false;
  const members = t.members || (t.members = []);
  let changed = false;
  if (Array.isArray(payload.join)) {
    for (const uid of payload.join) {
      if (uid && !members.includes(uid)) (members.push(uid), (changed = true));
    }
  }
  if (Array.isArray(payload.removed)) {
    for (const uid of payload.removed) {
      const i = members.indexOf(uid);
      if (i >= 0) (members.splice(i, 1), (changed = true));
    }
  }
  if (payload.left && payload.uid) {
    const i = members.indexOf(payload.uid);
    if (i >= 0) (members.splice(i, 1), (changed = true));
  }
  return changed;
}

async function announceJoin(threadId, uids) {
  const key = threadKeys[threadId];
  if (!key || !uids.length || !ws || ws.readyState !== WebSocket.OPEN) return;
  // publishedLabel, NOT rosterLabel: this text is read by every member.
  const payload = { name: session.name || "New member", text: `${session.name || "New member"} added ${nameList(uids.map(publishedLabel))}`, join: uids.slice(), ts: Date.now(), action: true };
  if (myUserId) payload.uid = myUserId;
  const blob = await encrypt(key, payload);
  ws.send(JSON.stringify({ type: "msg", thread_id: threadId, blob }));
}

// Announce that we're leaving a group, as our final act before the server drops
// our membership. Same shape as announceJoin (recipients render "Paul left"). The
// server gates every msg on membership, so we must get this stored BEFORE /leave —
// and the two travel on different channels (WebSocket vs HTTP), so we await the
// echo (proof of the write) with sendAndConfirm's timeout guard rather than firing
// and hoping it wins the race.
function announceLeave(threadId) {
  const key = threadKeys[threadId];
  if (!key || !ws || ws.readyState !== WebSocket.OPEN) return Promise.resolve();
  const payload = { name: session.name || "New member", text: `${session.name || "New member"} left`, left: true, ts: Date.now(), action: true };
  if (myUserId) payload.uid = myUserId;
  return encrypt(key, payload).then((blob) => sendAndConfirm(threadId, blob));
}

// Announce that someone (a person or a bot) was removed from a group ("Paul
// removed Bob"). Like announceJoin, sent as a normal thread-key-encrypted message
// carrying the removed members' ids so each recipient renders it locally. No
// leave-style echo race: the remover stays a member. The removed member is no
// longer in the thread, so the server won't deliver it to them.
async function announceRemove(threadId, uids) {
  const key = threadKeys[threadId];
  if (!key || !uids.length || !ws || ws.readyState !== WebSocket.OPEN) return;
  // publishedLabel, NOT rosterLabel: this text is read by every member.
  const payload = { name: session.name || "New member", text: `${session.name || "New member"} removed ${nameList(uids.map(publishedLabel))}`, removed: uids.slice(), ts: Date.now(), action: true };
  if (myUserId) payload.uid = myUserId;
  const blob = await encrypt(key, payload);
  ws.send(JSON.stringify({ type: "msg", thread_id: threadId, blob }));
}

// Build the chat.msg fold event for a plain message. Membership announcements
// (join/leave) get their text rewritten to the viewer's point of view here, so the
// live and history fold paths share one rewrite and can't drift.
function chatMsgEvent(payload) {
  const line = membershipLine(payload, myUserId, rosterLabel);
  return line ? { ...payload, type: "chat.msg", text: line } : { ...payload, type: "chat.msg" };
}

// createAppThread makes a personal app's single-member thread: a `self` thread
// whose name_blob is the ENCRYPTED app id, wrapped only to us. The server sees
// just another opaque self thread — it never learns which app it hosts.
async function createAppThread(appName) {
  const me = roster.find((e) => e.user_id === myUserId);
  if (!me || !me.public_key) return null;
  const { key, b64 } = await generateKey();
  const wrapped = await wrapThreadKey(b64, me.public_key);
  // Store the display title alongside the app id so native clients (which don't
  // have the app registry) can label the thread without knowing every app.
  const name_blob = await encrypt(key, { app: appName, title: (appByName(appName) || {}).title || appName });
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
  // A quiet app's thread exists (so its events have somewhere to land) but must
  // not force its own way into view on first use — hide it server-side before
  // loadThreads() ever has a chance to render it visible (issue #227).
  if (appIsQuiet(appName)) {
    hidden[r.thread_id] = true;
    await fetch(`/api/threads/${encodeURIComponent(r.thread_id)}/hidden`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token, hidden: true }),
    }).catch(() => {});
  }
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
  if (threadApp[id] && appWantsChatView(threadApp[id]) && !appChatOnly(threadApp[id]) && matchMedia("(max-width: 720px)").matches) appThreadView[id] = "interface";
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

// The chat mini-app (web/static/apps/chat.js) is the sole chat experience:
// every group/DM thread renders it full-pane.
function chatAppFor(id) {
  if (threadApp[id]) return null;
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
  // A delete tombstone (#583): the server hard-deleted this row's target and
  // left an empty marker so history/catch-up reads convey the delete. Fold it
  // through the exact event the live "delete" frame produces — same code path,
  // no parallel delete logic. (Nothing to decrypt; a tombstone's blob is empty.)
  if (m.tombstone_of) {
    foldHostEvent(threadId, "chat", { type: "chat.delete", msgId: m.tombstone_of });
    return;
  }
  try {
    const data = takeGossip(await decrypt(threadKeys[threadId], m.blob), false);
    if (data.type === "reaction") {
      foldHostEvent(threadId, "chat", { type: "chat.reaction", targetSid: data.targetSid, emoji: data.emoji, uid: data.uid, on: data.on, ts: data.ts });
      return;
    }
    if (isAppType(data.type)) {
      foldEvent(threadId, data, { id: m.id, ts: data.ts });
      // The event also projects into the conversation — the same one-log-two-
      // views idea as a companion app-thread: an app-thread's own event in the
      // app's voice, a group/DM chat's in the group form (attributed action
      // line / app bubble). Not gated on foldEvent's return: the event may
      // already be inside the app's snapshot or a catch-up fold, but the chat
      // app (snapshot: false) still needs the line, and its own per-message
      // dedupe makes repeats no-ops.
      if (threadApp[threadId]) foldAppEventBubble(threadId, threadApp[threadId], data, { id: m.id, ts: data.ts });
      else foldGroupAppEventBubble(threadId, appForType(data.type), data, { id: m.id, ts: data.ts });
      return;
    }
    if (data.type || (!data.text && !data.attachments)) return;
    foldHostEvent(threadId, "chat", chatMsgEvent(data), { id: m.id, ts: data.ts || m.created_at * 1000 });
    // Carry the (post-edit) text, matching the live edit frame's fold event.
    // With state built fresh from server rows this was redundant (the chat.msg
    // fold above already had the new text); over a pre-seeded local store it's
    // load-bearing — the chat.msg fold dedupes against the CACHED text, and
    // only this event updates a message edited while this device was away.
    if (m.edited_at) foldHostEvent(threadId, "chat", { type: "chat.edit", msgId: m.id, text: data.text || "" });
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
    // Chat-only: the conversation IS the thread, always. Companion: the chat
    // view by default, its interface in the "interface" view.
    if (!appWantsChatView(owner)) return owner;
    if (appChatOnly(owner)) return "chat";
    return (appThreadView[id] || appDefaultView(owner)) === "interface" ? owner : "chat";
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

// The group-chat sibling of foldAppEventBubble: in a chat with apps added, an
// app's events project into the conversation too — but ATTRIBUTED. An action
// projection leads with the actor ("Ciara added “buy milk”" — a group has many
// hands, unlike a personal app-thread where every act is yours); a message
// projection (a reminder firing) stays a bubble in the app's own voice. Apps
// with no chatMessage stay silent in the feed, as everywhere. The actor reads
// "You" for the reader's own action, same as a membership line (membershipLine
// in format.js) — an app never needs to know who's reading to get this right.
function foldGroupAppEventBubble(threadId, app, event, meta) {
  if (!app || typeof app.chatMessage !== "function") return;
  let line = null;
  try {
    // The { group: true } hint lets an app word a projection for many readers
    // (Reminders' fire bubble drops "you asked me" in a group). Apps that
    // don't care simply ignore the second argument.
    line = app.chatMessage(event, { group: true });
  } catch {}
  const text = typeof line === "string" ? line : line && line.text;
  if (!text) return;
  const ts = event.ts || (meta && meta.ts) || Date.now();
  const action = typeof line === "object" && !!line.action;
  const actorName = event.uid && event.uid === myUserId ? "You" : event.name || "Someone";
  foldHostEvent(
    threadId,
    "chat",
    action
      ? { type: "chat.msg", name: event.name || "", text: `${actorName} ${text}`, uid: event.uid || "", ts, action: true }
      : { type: "chat.msg", name: app.title || app.name, text, uid: "app:" + app.name, ts },
    meta,
  );
}

// Fold one stored message of an app-thread for BOTH views at once: the owning
// app's state (App view) and a bot bubble (Chat view). A plain untyped note you
// typed in the chat view folds as an ordinary chat message.
async function foldAppThreadMessage(threadId, ownerApp, m) {
  // Delete tombstones fold in app-threads too — a note unsent in the Chat view
  // must drop from a device that missed the live frame (#583).
  if (m.tombstone_of) {
    foldHostEvent(threadId, "chat", { type: "chat.delete", msgId: m.tombstone_of });
    return;
  }
  try {
    const data = takeGossip(await decrypt(threadKeys[threadId], m.blob), false);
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
    if (chatAppFor(id)) {
      catchUpActiveMessages();
      // Added-apps state may have changed while parked (live folds keep it
      // current), and stashAppPane cleared the Interface pane — refresh both.
      refreshGroupAppsUI(id);
    }
    return;
  }
  pane.textContent = "";
  resetThread(id);
  await seedAppState(id);
  if (gen !== openSeq) return;
  // Local-first for the chat app (#457): a thread we've seen before folds its
  // cached ciphertext rows — instant, offline-capable — then reconciles with a
  // background refetch (fold dedupe by id; edits refold via edited_at; deletes
  // replay via tombstone rows). First-ever opens still fetch below.
  if (appName === "chat" && !embed && threadKeys[id]) {
    const rows = await storeRecentMessages(id, 100);
    if (gen !== openSeq) return;
    if (rows.length) {
      for (const m of rows) await chatAppFoldMessage(id, m);
      if (gen !== openSeq) return;
      renderMiniApp(id, appName, pane);
      appPaneCache[id] = { root: null, scrollTop: null, loaded: true };
      if (chatAppFor(id)) refreshGroupAppsUI(id);
      catchUpActiveMessages();
      return;
    }
  }
  try {
    const r = await (
      await fetch(`/api/messages?token=${encodeURIComponent(session.token)}&thread=${encodeURIComponent(id)}`)
    ).json();
    if (gen !== openSeq) return;
    if (appName === "chat" && !embed) storePutMessages(id, r.messages || []).catch(() => {});
    for (const m of r.messages || []) {
      // The chat app consumes the classic protocol (chatAppFoldMessage folds each
      // message with its server-side trimmings); a takeover app-thread folds only
      // its own typed events into state.
      if (appName === "chat") await chatAppFoldMessage(id, m);
      else {
        try {
          const data = takeGossip(await decrypt(threadKeys[id], m.blob), false);
          if (isAppType(data.type)) foldEvent(id, data, { id: m.id, ts: data.ts });
        } catch {}
      }
    }
    if (gen !== openSeq) return;
    renderMiniApp(id, appName, pane);
    appPaneCache[id] = { root: null, scrollTop: null, loaded: true };
    // The fold may have revealed apps added to this group (snapshot + history)
    // — the widget bar and Interface pane paint only now that state exists.
    if (chatAppFor(id)) refreshGroupAppsUI(id);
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
  // interface). A COMPANION app-thread defaults to split; a GROUP chat with
  // apps added defaults to chat (a group is first a conversation — the widget
  // bar is the way in); a normal chat OR a takeover app-thread has NO view
  // attribute (→ the single pane fills, the empty interface pane hides), so
  // neither can inherit a stale one.
  if (threadApp[id] && appWantsChatView(threadApp[id]) && !appChatOnly(threadApp[id]))
    tv.dataset.appView = appThreadView[id] || appDefaultView(threadApp[id]);
  else if (!threadApp[id] && chatAppFor(id) && groupAppsFor(id).length) tv.dataset.appView = appThreadView[id] || "chat";
  else delete tv.dataset.appView;
}

// Re-draw whatever the active thread hosts: an app full-pane (personal
// app-thread or the chat app), or the shared-app panel above a normal chat feed.
// Called after each folded event.
function renderActiveSurfaces() {
  const owner = threadApp[activeId];
  if (owner) {
    if (appChatOnly(owner)) {
      // Chat-only: the conversation is the whole surface.
      renderMiniApp(activeId, "chat", document.getElementById("app-pane"));
    } else if (appWantsChatView(owner)) {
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
  if (appName) {
    renderMiniApp(activeId, appName, document.getElementById("app-pane"));
    // A group chat with an added app in view: its Interface pane folds off the
    // same log, so redraw it alongside the conversation.
    renderGroupAppPane(activeId);
  } else renderSurfaces(activeId, document.getElementById("app-surface"));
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

// Pull a poster frame (JPEG), native dimensions, and duration out of a video
// File entirely client-side — the server only ever holds ciphertext, so it can't
// make a thumbnail. We draw the first decodable frame to a canvas and re-encode
// it small (which also strips any metadata). Resolves with a null posterBytes on
// failure (a codec the browser can't decode, a draw that throws) — the clip still
// uploads and plays wherever the format is supported. Never rejects.
function videoMeta(file, maxPosterDim = 640) {
  return new Promise((resolve) => {
    const url = URL.createObjectURL(file);
    const v = document.createElement("video");
    v.muted = true;
    v.playsInline = true;
    v.preload = "auto";
    // Safari won't decode/paint frames from a *detached* <video>, so a canvas draw
    // would come out blank — keep it in the DOM but off-screen while we grab the
    // frame, then remove it.
    // Keep it in the DOM but off-screen at its NATURAL size while we grab a frame.
    // Safari won't decode frames for a detached or effectively-invisible video (a
    // 1px/opacity:0 element blanks the canvas), so only push it off-screen.
    v.style.cssText = "position:fixed;left:-9999px;top:0;pointer-events:none";
    document.body.appendChild(v);

    let done = false;
    let w = 0, h = 0, dur = 0; // captured at loadedmetadata, so dims survive a failed frame grab
    const finish = (posterBytes) => {
      if (done) return;
      done = true;
      clearTimeout(guard);
      try { v.pause(); } catch { /* ignore */ }
      URL.revokeObjectURL(url);
      v.remove();
      resolve({ w, h, dur, posterBytes });
    };
    // Give up (still returning any dims we captured) if decoding stalls.
    const guard = setTimeout(() => finish(null), 8000);

    const grab = async () => {
      if (done || !w || !h) return;
      let posterBytes = null;
      try {
        const scale = Math.min(maxPosterDim / w, maxPosterDim / h, 1);
        const cw = Math.max(1, Math.round(w * scale)), ch = Math.max(1, Math.round(h * scale));
        const canvas = document.createElement("canvas");
        canvas.width = cw;
        canvas.height = ch;
        canvas.getContext("2d").drawImage(v, 0, 0, cw, ch);
        const blob = await new Promise((r) => canvas.toBlob(r, "image/jpeg", 0.8));
        if (blob && blob.size > 0) posterBytes = new Uint8Array(await blob.arrayBuffer());
      } catch { /* undecodable frame → no poster (dims kept) */ }
      finish(posterBytes);
    };

    v.onerror = () => finish(null);
    v.onloadedmetadata = () => {
      w = v.videoWidth || 0;
      h = v.videoHeight || 0;
      dur = v.duration || 0;
    };
    // Playing muted forces Safari to actually decode a frame (a paused video
    // often won't); grab once it's advancing, then stop. Seek fallback if play
    // is blocked.
    v.oncanplay = () => {
      v.play().catch(() => { try { v.currentTime = Math.min(0.1, (dur || 0) / 2); } catch { /* ignore */ } });
    };
    v.onplaying = () => { setTimeout(grab, 150); };
    v.onseeked = grab;
    v.src = url;
  });
}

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
  // The BlurHash placeholder, from a tiny second draw (DCT cost is O(pixels) —
  // hash a ~32px thumbnail, never the full image). Rides INSIDE the encrypted
  // payload (attachments[].bh) like w/h — it's derived from image content.
  let bh = null;
  try {
    const ts = Math.min(1, 32 / Math.max(w, h));
    const tw = Math.max(1, Math.round(w * ts));
    const th = Math.max(1, Math.round(h * ts));
    const tiny = document.createElement("canvas");
    tiny.width = tw;
    tiny.height = th;
    tiny.getContext("2d").drawImage(bitmap, 0, 0, tw, th);
    bh = encodeBlurhash(tiny.getContext("2d").getImageData(0, 0, tw, th).data, tw, th);
  } catch {
    // No hash is fine — receivers keep the flat placeholder.
  }
  return { bytes: new Uint8Array(await out.arrayBuffer()), type: "image/jpeg", w, h, bh };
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

// Fetch + decrypt a blob to raw bytes (no object URL) — for consumers that
// need the plaintext itself (the setup flow re-posting a sent photo as the
// branding image; fetch(blob:) is blocked by the page CSP's connect-src).
async function loadBlobBytes(id, threadId = activeId) {
  const key = threadKeys[threadId];
  if (!key) return null;
  try {
    const resp = await fetch(`/api/blob/${encodeURIComponent(id)}?token=${encodeURIComponent(session.token)}`);
    if (!resp.ok) return null;
    return await decryptBytes(key, new Uint8Array(await resp.arrayBuffer()));
  } catch {
    return null;
  }
}

// Fetch + decrypt a blob (with the active thread's key), cached as an object URL.
// `type` (optional) sets the Blob's MIME so non-image files open/download right.
async function loadBlob(id, threadId = activeId, type, onProgress) {
  if (blobURLs[id]) return blobURLs[id];
  const key = threadKeys[threadId];
  if (!key) return null;
  try {
    const resp = await fetch(`/api/blob/${encodeURIComponent(id)}?token=${encodeURIComponent(session.token)}`);
    if (!resp.ok) return null;
    let buf;
    const total = Number(resp.headers.get("Content-Length")) || 0;
    // Stream the body so download progress can drive the video card's radial ring
    // (fetch CAN observe download progress, unlike upload); plain read otherwise.
    if (onProgress && total && resp.body && resp.body.getReader) {
      const reader = resp.body.getReader();
      const chunks = [];
      let received = 0;
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        chunks.push(value);
        received += value.length;
        onProgress(Math.min(1, received / total));
      }
      buf = new Uint8Array(received);
      let off = 0;
      for (const c of chunks) { buf.set(c, off); off += c.length; }
    } else {
      buf = new Uint8Array(await resp.arrayBuffer());
    }
    const plain = await decryptBytes(key, buf);
    const url = URL.createObjectURL(new Blob([plain], type ? { type } : undefined));
    blobURLs[id] = url;
    return url;
  } catch {
    return null;
  }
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
  // An app-rendered thread (the chat app, or a personal app-thread) catches up
  // through the fold: re-fetch the window, fold anything unseen (per-message-id
  // dedupe makes the rest no-ops), re-render. Without this, messages missed while
  // the socket was down would only appear after leaving and re-entering the thread.
  if (activeAppFor(id)) {
    try {
      const r = await (
        await fetch(`/api/messages?token=${encodeURIComponent(session.token)}&thread=${encodeURIComponent(id)}`)
      ).json();
      if (id !== activeId) return;
      // Same gate as the open path: only chat-feed threads hydrate from the
      // store today, so only they write through (app-thread rows would be
      // dead weight until an app-thread hydrate exists).
      if (!embed && chatAppFor(id)) storePutMessages(id, r.messages || []).catch(() => {});
      for (const m of r.messages || []) await chatAppFoldMessage(id, m);
      renderActiveSurfaces();
      refreshGroupAppsUI(id); // an app add/remove may have landed while offline
    } catch (e) {
      console.error("catch up (lab)", e);
    }
    return;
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
    // Whatever we just caught up on in the open thread, the user is looking at
    // — advance the synced watermark (only now that last_at is current).
    if (document.hasFocus()) onSawActiveThread();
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
    // Tamper evidence: verify any new checkpoints now, then on a slow tick —
    // the sweep server-side runs every 5 minutes, so match its cadence. Show
    // the failure banner up front if a past session left an unresolved alert.
    if (integrityTimer) clearInterval(integrityTimer);
    renderIntegrityBanner();
    integrity.poll().then(sampleIntegrity);
    integrityTimer = setInterval(() => integrity.poll().then(sampleIntegrity), 5 * 60 * 1000);
    // A reconnect (not the first connect) means we were offline — pull anything
    // the socket missed while it was down. The initial connect follows boot()'s
    // fresh load, so there's nothing to catch up on then. Presence transitions
    // don't resync (they're ephemeral), so re-pull the roster snapshot too.
    if (everConnected) {
      resyncActive();
      loadRoster().then(renderThreadList).catch(() => {});
    }
    everConnected = true;
    // If we just came back from an OAuth consent redirect, finish it now that the
    // socket's open and roster/threads are loaded.
    completeOAuthReturn();
  };
  ws.onmessage = async (ev) => {
    let msg;
    try {
      msg = JSON.parse(ev.data);
    } catch {
      return;
    }
    if (msg.type === "joined") {
      // Someone claimed an invite: swap any pending-invite card for the live
      // DM and pick up the new roster entry — no reload needed on this side.
      await loadRoster();
      await loadThreads();
      await refreshNamesUI();
      renderThreadList();
      const t = activeId && threads.find((x) => x.id === activeId);
      // openThread(activeId) would no-op (the already-open guard), so refresh
      // the pending card directly: the joiner now has a key, so it clears and
      // the feed + composer come back.
      if (t && (t.members || []).includes(msg.user_id)) updatePendingBanner(t);
      return;
    }
    if (msg.type === "instance_key_nudge") {
      // A member lacks the instance key. The nudge names WHO needs it, but we
      // never wrap to a key handed to us in a raw frame — a compromised server
      // could forge one and harvest members' names/photos. Reload the roster and
      // wrap only to the public key the server has PUBLISHED for that user (a
      // claimed member). The inviter shares the joiner's pending DM, so their
      // roster includes the joiner and the grant flows; an unseen/forged nudge
      // is simply ignored (the joiner re-nudges until a holder who sees them is
      // online).
      if (instanceKeyB64 && msg.user_id) {
        try {
          await loadRoster();
          const target = roster.find((e) => e.user_id === msg.user_id && e.public_key);
          if (target) {
            const wrapped = await wrapThreadKey(instanceKeyB64, target.public_key);
            await fetch("/api/instance-key", {
              method: "POST",
              headers: { "Content-Type": "application/json" },
              body: JSON.stringify({ token: session.token, grants: [{ user_id: target.user_id, wrapped }] }),
            });
          }
          await refreshNamesUI(); // the joiner may be new to our roster too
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
    if (msg.type === "tier_key_nudge") {
      // A member of an access level we hold the key for needs their copy. Same
      // rule as the instance-key nudge: never wrap to a key from a raw frame —
      // refresh, then wrap only to the PUBLISHED key of a current level member.
      const b64 = tierKeyB64[msg.tier_id];
      if (b64 && msg.user_id) {
        try {
          await Promise.all([loadRoster(), loadTiers()]);
          const target = roster.find((e) => e.user_id === msg.user_id && e.public_key);
          const level = tiers.find((t) => t.id === msg.tier_id);
          if (target && level && (level.members || []).includes(target.user_id)) {
            const wrapped = await wrapThreadKey(b64, target.public_key);
            await fetch(`/api/tiers/${encodeURIComponent(msg.tier_id)}/keys`, {
              method: "POST",
              headers: { "Content-Type": "application/json" },
              body: JSON.stringify({ token: session.token, grants: [{ user_id: target.user_id, wrapped }] }),
            });
          }
        } catch {}
      }
      return;
    }
    if (msg.type === "tier_key_granted" || msg.type === "tiers_changed") {
      // Our level set or key state changed — refetch (loadTiers unwraps the
      // new copy, or nudges holders if we were just assigned without one).
      await loadTiers();
      // A gated group may have been skipped while its level key was missing.
      if (threads.some((t) => t.open_key && !threadKeys[t.id])) {
        await loadThreads();
        renderThreadList();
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
    if (msg.type === "presence") {
      // Someone came online / went away / left. Roster is the store; repaint
      // the surfaces that read it — the (possibly filtered) chat list and the
      // open thread's header status line / online count.
      const e = roster.find((x) => x.user_id === msg.user_id);
      if (e && e.presence !== msg.presence) {
        e.presence = msg.presence;
        renderThreadList();
        if (activeId && document.getElementById("thread-title")) paintThreadHeader(activeId);
      }
      return;
    }
    if (msg.type === "description") {
      const e = roster.find((x) => x.user_id === msg.user_id);
      if (e) {
        e.description_blob = msg.description_blob;
        e.about = "";
        if (msg.description_blob && instanceKey) {
          try {
            e.about = await decrypt(instanceKey, msg.description_blob);
          } catch {}
        }
      }
      return;
    }
    if (msg.type === "avatar") {
      const e = roster.find((x) => x.user_id === msg.user_id);
      if (e) {
        e.avatar = msg.blob_id;
        e.avatarAlt = "";
        if (msg.alt_blob && instanceKey) {
          decrypt(instanceKey, msg.alt_blob)
            .then((alt) => {
              e.avatarAlt = alt;
            })
            .catch(() => {});
        }
      }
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
    if (msg.type === "report_filed") {
      // A report just landed (admins' connections only get this frame). If
      // the Admin app is on screen its queue repaints; push covers the rest.
      if (isAdmin()) renderActiveSurfaces();
      return;
    }
    if (msg.type === "report_notice") {
      // The server's once-per-burst report signal (admins only, throttled
      // server-side). The FRAME drives the dot and the hidden-tab banner —
      // a self-posted bubble can't light your own dot — and one visible
      // session writes the durable line into the Admin stream. Fully closed
      // apps are covered by the plaintext push instead.
      const adminTid = Object.keys(threadApp).find((id) => threadApp[id] === "admin");
      if (adminTid) {
        unread[adminTid] = true;
        renderThreadList();
      }
      const n = Number(msg.n) || 1;
      const body = n > 1 ? `${n} reports are waiting for review.` : "A report is waiting for review.";
      if (
        typeof Notification !== "undefined" &&
        Notification.permission === "granted" &&
        document.visibilityState !== "visible"
      ) {
        try {
          new Notification("New report", { body, tag: "lchat-app-admin" });
        } catch {}
      }
      // Two visible devices of the same admin could both write the line — a
      // rare, benign duplicate in a personal stream; the dot logic above is
      // per-device and immune.
      if (adminTid && document.visibilityState === "visible" && threadKeys[adminTid] && ws && ws.readyState === WebSocket.OPEN) {
        const payload = { type: "admin.report", n, name: session.name || "", uid: myUserId, ts: Date.now() };
        encrypt(threadKeys[adminTid], payload)
          .then((blob) => ws.send(JSON.stringify({ type: "msg", thread_id: adminTid, blob })))
          .catch(() => {});
      }
      return;
    }
    if (msg.type === "dm_closed" || msg.type === "dm_reopened") {
      // Either party ended (or revived) this DM. An open pane swaps between
      // composer and closed banner live; the list updates its hidden state.
      const tid = msg.thread_id;
      dmClosed[tid] = msg.type === "dm_closed";
      if (msg.type === "dm_closed") hidden[tid] = true;
      renderThreadList();
      if (activeId === tid) renderActiveSurfaces();
      return;
    }
    if (msg.type === "read") {
      // Our own read watermark advanced on another of this user's devices (the
      // server routes this frame only to the owner's connections) — clear the
      // dot if that mark covers the thread's newest message. Also echoes back
      // to the device that POSTed it; the max() makes that a no-op.
      const tid = msg.thread_id;
      readMarks[tid] = Math.max(readMarks[tid] || 0, msg.last_read_at || 0);
      const t = threads.find((x) => x.id === tid);
      if (t && unread[tid] && (t.last_at || 0) <= readMarks[tid]) {
        unread[tid] = false;
        renderThreadList();
      }
      return;
    }
    if (msg.type === "apps_changed") {
      // Something in the app set changed: a member app (bot build / App Studio),
      // or an admin-installed custom app (an ES module, which needs a reload).
      if (recentLocalDeploy()) {
        // We deployed it ourselves — App Studio already registered it live and
        // suppressed its own reload; just refresh the surfaces.
        loadMemberAppsNow().then(() => activeId && renderActiveSurfaces());
        return;
      }
      // Register any new MEMBER apps live so they're usable immediately (no
      // reload needed for those), then — rather than yank the page out from
      // under someone — SUBTLY offer a reload for anything that needs a fresh
      // module load (custom apps, or a code update to an app already loaded).
      loadMemberAppsNow().then(() => activeId && renderActiveSurfaces());
      if (!hasUnsentDraft()) offerAppReload();
      return;
    }
    if (msg.type === "edit") {
      // Chat app: an edit (server-verified author) replaces the message text in
      // the fold; the original feed's in-place bubble update follows unchanged.
      if (!embed) storeApplyEdit(msg.thread_id, msg.id, msg.blob, msg.edited_at).catch(() => {});
      if (chatAppFor(msg.thread_id) && threadKeys[msg.thread_id]) {
        try {
          const nd = await decrypt(threadKeys[msg.thread_id], msg.blob);
          foldHostEvent(msg.thread_id, "chat", { type: "chat.edit", msgId: msg.id, text: nd.text || "" });
          if (msg.thread_id === activeId) renderActiveSurfaces();
        } catch {}
      }
      return;
    }
    if (msg.type === "delete") {
      // Chat app: a delete (server-verified author, ciphertext hard-deleted
      // upstream) removes the message from the fold. The local store drops its
      // ciphertext too — deleting really deletes, here as on the server —
      // and the in-memory search index forgets it the same moment.
      if (!embed) storeDeleteMessage(msg.thread_id, msg.id).catch(() => {});
      searchIdx.dropMessage(msg.thread_id, msg.id);
      if (chatAppFor(msg.thread_id)) {
        foldHostEvent(msg.thread_id, "chat", { type: "chat.delete", msgId: msg.id });
        if (msg.thread_id === activeId) renderActiveSurfaces();
      }
      // Hard-deleted upstream: drop the bubble + its tracked state. (A separator
      // above it may briefly linger; harmless and gone on next thread open.)
      return;
    }
    if (msg.type === "typing") {
      onTyping(msg);
      return;
    }
    if (msg.type !== "msg") return;
    const tid = msg.thread_id;
    // Echo of a message we're awaiting confirmation for (the server stores before
    // it broadcasts, so seeing it back means it's durably persisted). Resolve it
    // before any early return below, so announceLeave can proceed to /leave.
    if (msg.blob && pendingSends.has(msg.blob)) pendingSends.get(msg.blob)();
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
    // Persist the stored row (#457) — the same ciphertext the server just
    // stored, so the next reload paints this message without a fetch. Same
    // chat-feed gate as every other write site: only chat threads hydrate
    // from the store today.
    if (!embed && msg.id && chatAppFor(tid)) {
      storePutMessages(tid, [{ id: msg.id, created_at: msg.created_at, blob: msg.blob }]).catch(() => {});
    }
    // New activity normally reopens a closed chat — the server clears its hidden
    // flag on every message insert (db.go's insertMessage), unconditionally,
    // because it never learns which app owns a thread (see CLAUDE.md) and so
    // can't tell a quiet app's activity from anything else. A quiet app's
    // thread must stay exactly as the user left it, so when activity lands in
    // one we're keeping hidden, reassert the hide the server just cleared
    // (issue #227) — otherwise the very next reload would show it again.
    if (hidden[tid] && appIsQuiet(threadApp[tid])) {
      fetch(`/api/threads/${encodeURIComponent(tid)}/hidden`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: session.token, hidden: true }),
      }).catch(() => {});
    } else {
      hidden[tid] = false;
    }
    // Decrypt once up front: the payload feeds the list preview, and the sender
    // identity inside it decides the unread dot — your own message (sent from
    // another device or tab) must not light the chat up, and replying elsewhere
    // means you've read it, so it clears an existing dot too.
    let payload = null;
    try {
      payload = await decrypt(threadKeys[tid], msg.blob);
    } catch {}
    // Tamper-evidence gossip: compare the sender's chain head against ours and
    // strip it before anything downstream (folds, previews) sees the payload.
    // Own echoes still compare (per-device split view) but don't count as peers.
    takeGossip(payload, payload && payload.uid && payload.uid !== myUserId);
    // A reaction event: fold it so the target bubble's chips update live, then
    // stop — reactions stay silent in the thread list (no preview, no unread
    // dot, no native notify), like the plaintext reaction frames they replace.
    // last_at still advances (the server counts the event as the thread's
    // latest message, so a reload would order the list the same way).
    if (payload && payload.type === "reaction") {
      foldHostEvent(tid, "chat", { type: "chat.reaction", targetSid: payload.targetSid, emoji: payload.emoji, uid: payload.uid, on: payload.on, ts: payload.ts });
      if (tid === activeId) renderActiveSurfaces();
      const rt = threads.find((x) => x.id === tid);
      if (rt) rt.last_at = msg.created_at || Math.floor(Date.now() / 1000);
      if (tid === activeId && document.hasFocus()) markThreadRead(tid);
      renderThreadList();
      return;
    }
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
      } else {
        foldEvent(tid, payload, { id: msg.id, ts: payload.ts });
        // A group/DM chat: the event also projects into the conversation (an
        // attributed action line / app bubble), like a companion thread's chat view.
        if (chatAppFor(tid)) foldGroupAppEventBubble(tid, appForType(payload.type), payload, { id: msg.id, ts: payload.ts });
        if (tid === activeId) {
          renderActiveSurfaces();
          // An app was added or removed: the header widget bar (and possibly
          // the visible pane) changes for everyone, live.
          if ((appForType(payload.type) || {}).name === "groupapps") refreshGroupAppsUI(tid);
        }
      }
      notifyLive(tid, payload);
      const pv = appPreview(payload);
      if (pv) threadPreview[tid] = pv;
      if (tid !== activeId && appUnread(payload) && !ownMessage(payload, myUserId, session.name)) {
        unread[tid] = true;
      }
      const at = threads.find((x) => x.id === tid);
      if (at) at.last_at = msg.created_at || Math.floor(Date.now() / 1000);
      // Watching the app live counts as reading — advance the synced watermark.
      if (tid === activeId && document.hasFocus()) markThreadRead(tid);
      renderThreadList();
      return;
    }
    // Chat app: a plain message (no type; text and/or attachments) folds into the
    // chat app so the feed stays live alongside original clients. Also for an
    // app-thread's chat view — it's a regular DM, so notes you type there just work
    // (folded + rendered), whether or not its bot ever replies.
    // A membership announce (join/left/removed) carries the roster delta —
    // apply it before the render below so live counts (an open group's intro
    // "N people here") reflect it immediately.
    if (payload && (payload.join || payload.removed || payload.left)) {
      if (applyMembershipDelta(tid, payload) && tid !== activeId) renderThreadList();
    }
    if ((chatAppFor(tid) || threadApp[tid]) && payload && !payload.type && (payload.text || payload.attachments)) {
      foldHostEvent(tid, "chat", chatMsgEvent(payload), { id: msg.id, ts: payload.ts });
      if (tid === activeId) renderActiveSurfaces();
    }
    if (tid !== activeId) {
      unread[tid] = !ownMessage(payload, myUserId, session.name);
    }
    // Refresh the chat-list preview + last-activity time for this thread. last_at
    // is what floats this thread to the top on the next renderThreadList (the list
    // sorts by recency), so it's updated whether or not the thread is active.
    const t = threads.find((x) => x.id === tid);
    if (t) {
      t.last_at = msg.created_at || Math.floor(Date.now() / 1000);
      if (payload) {
        previewPayload[tid] = payload;
        const preview = previewText(t, payload);
        threadPreview[tid] = preview;
        maybeNativeNotify(tid, payload, preview);
      }
    }
    // Actually reading it live (thread open, window focused) advances the
    // synced watermark — your other devices' dots clear without a tap here.
    if (tid === activeId && document.hasFocus()) markThreadRead(tid);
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
    if (integrityTimer) {
      clearInterval(integrityTimer);
      integrityTimer = null;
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

  // Open/close for discovery: any member may flip it (groups are flat, like
  // rename). Opening ships the group key encrypted under the instance key —
  // once; the server never overwrites a stored open_key — so the choice is
  // only offered when this device holds both keys it needs to mint the blob.
  let openCb = null;
  let defaultCb = null;
  let gateSel = null;
  // First open needs wrap keys on this device; a reopen needs none (the
  // server kept the blob) — so an already-opened group offers the toggle to
  // any member.
  if ((instanceKey && threadKeyB64[id]) || t.open_key) {
    const optRow = (label, descText) => {
      const row = document.createElement("label");
      row.className = "opt-row";
      const cb = document.createElement("input");
      cb.type = "checkbox";
      const txt = document.createElement("span");
      txt.textContent = label;
      const desc = document.createElement("span");
      desc.className = "opt-desc";
      desc.textContent = descText;
      txt.appendChild(desc);
      row.appendChild(cb);
      row.appendChild(txt);
      card.appendChild(row);
      return cb;
    };
    openCb = optRow("Open group", "Anyone in this space can find it under Discover and join.");
    openCb.checked = t.visibility === "open";
    // The level gate: pickable until the group first opens (the open_key is
    // wrapped under the chosen key), then fixed — server-enforced, so the UI
    // states it rather than offering a dead control.
    if (t.open_key) {
      if (t.open_tier) {
        const lvl = tiers.find((x) => x.id === t.open_tier);
        const note = document.createElement("span");
        note.className = "opt-desc";
        note.style.margin = "0 0 6px 30px";
        note.textContent = `Only ${lvl ? lvl.name : "one access level"} can find and join — fixed once a group has opened.`;
        card.appendChild(note);
      }
    } else {
      const myLevels = tiers.filter((x) => x.mine && tierKeyB64[x.id]);
      if (myLevels.length) {
        gateSel = document.createElement("select");
        gateSel.className = "sheet-input";
        gateSel.setAttribute("aria-label", "Who can find and join");
        const all = document.createElement("option");
        all.value = "";
        all.textContent = "Everyone in this space";
        gateSel.appendChild(all);
        for (const x of myLevels) {
          const o = document.createElement("option");
          o.value = x.id;
          o.textContent = `Only ${x.name}`;
          gateSel.appendChild(o);
        }
        gateSel.style.display = openCb.checked ? "" : "none";
        openCb.addEventListener("change", () => {
          gateSel.style.display = openCb.checked ? "" : "none";
        });
        card.appendChild(gateSel);
      }
    }
    // Default groups are space policy (who lands where on arrival), so the
    // choice is admin-only — and only meaningful while the group is open.
    const meEntry = roster.find((e) => e.user_id === myUserId);
    if (meEntry && meEntry.role === "admin" && !t.open_tier) {
      defaultCb = optRow(
        "New members join automatically",
        "Everyone who joins the space starts in this group. Nobody already here is added.",
      );
      defaultCb.checked = !!t.default_join;
      const syncDefault = () => {
        defaultCb.disabled = !openCb.checked;
        if (!openCb.checked) defaultCb.checked = false;
      };
      syncDefault();
      openCb.addEventListener("change", syncDefault);
    }
  }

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
    const flipOpen = openCb && openCb.checked !== (t.visibility === "open");
    const flipDefault = defaultCb && defaultCb.checked !== !!t.default_join;
    if (next !== stored || flipOpen || flipDefault) {
      save.disabled = true;
      try {
        if (next !== stored) {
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
        }
        if (flipOpen) {
          const body = { token: session.token, visibility: openCb.checked ? "open" : "invite" };
          if (openCb.checked) {
            // First open: wrap under the picked gate's key (or the instance
            // key for everyone). Reopen: send NO key — the server kept the
            // original open_key (never overwritten), it only wants the
            // original gate named again. That keeps close/reopen symmetric:
            // any member can do either, wrap keys not required.
            const gate = t.open_key ? t.open_tier || "" : (gateSel && gateSel.value) || "";
            if (!t.open_key) {
              const src = gate ? tierKeys[gate] : instanceKey;
              if (!src) throw new Error("no wrapping key");
              body.open_key = await encrypt(src, { k: threadKeyB64[id] });
            }
            if (gate) body.open_tier = gate;
          }
          const r = await fetch(`/api/threads/${encodeURIComponent(id)}/visibility`, {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify(body),
          });
          if (!r.ok) throw new Error("server");
          t.visibility = openCb.checked ? "open" : "";
          if (openCb.checked && !t.open_tier && gateSel && gateSel.value) t.open_tier = gateSel.value;
          if (openCb.checked && !t.open_key) t.open_key = "set"; // gate now fixed; the real blob arrives on the next loadThreads
        }
        if (flipDefault) {
          // After the visibility flip on purpose: making a group open AND
          // default in one save must open it first (the server refuses a
          // default flag on a closed group).
          const r = await fetch(`/api/threads/${encodeURIComponent(id)}/default`, {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ token: session.token, default: defaultCb.checked }),
          });
          if (!r.ok) throw new Error("server");
          t.default_join = defaultCb.checked;
        }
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

// Open the DM with someone, creating it on first use — the one "Message them"
// behaviour behind the profile card, the member sheet, and the mention menu.
async function openOrCreateDM(uid) {
  const dm = existingDM(uid);
  if (dm) return openThread(dm.id); // already have a DM — reopen it, don't start a second
  try {
    const id = await createThread([uid], { group: false });
    await loadThreads();
    renderThreadList();
    openThread(id);
  } catch (e) {
    // Their DM door is closed (issue #578) — tell the caller so the button
    // that asked can say so inline instead of failing silently.
    if (String(e && e.message).includes("dms closed")) return false;
    console.error(e);
  }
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

    // The identity area (avatar + name); tapping a member opens their profile
    // card (the contacts-app convention) — Message lives on the card, so a
    // stray tap no longer starts a DM you didn't want.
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
    // Presence beside the name — this sheet is where a mixed room's status
    // lives (the header shows only the people-online count).
    if (entry && presenceLabel(entry.presence)) {
      const st = document.createElement("span");
      st.className = "member-presence";
      setPresenceLine(st, entry.presence);
      lbl.appendChild(st);
    }
    // Name (+badge +presence) with their "about me" line stacked beneath.
    const idcol = document.createElement("span");
    idcol.style.minWidth = "0";
    idcol.appendChild(lbl);
    if (entry && !entry.is_agent && entry.about) {
      const d = document.createElement("span");
      d.className = "helper-desc";
      d.textContent = entry.about;
      idcol.appendChild(d);
    }
    main.appendChild(idcol);
    if (!me)
      main.onclick = () => {
        backdrop.remove();
        viewProfile(uid);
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

// A member's profile card: photo, name (with the BOT/AI badge for agents), and
// their "about me" — for agents, the admin's Helpers-catalog blurb. Opened by
// tapping a DM's header title; groups show the same lines in the member list.
function viewProfile(uid) {
  const e = roster.find((x) => x.user_id === uid);
  if (!e) return;
  const backdrop = modal();
  const card = backdrop.querySelector(".sheet");
  const av = avatarEl(displayNameFor(nicknames[uid], e.label) || "?", () => avatarFor(uid));
  av.classList.add("avatar-lg");
  const avWrap = document.createElement("div");
  avWrap.style.cssText = "text-align:center;margin:6px 0 12px";
  avWrap.appendChild(av);
  card.appendChild(avWrap);
  const name = document.createElement("h2");
  name.style.cssText = "display:flex;align-items:center;justify-content:center";
  const nm = document.createElement("span");
  nm.textContent = displayNameFor(nicknames[uid], e.label) || "Someone";
  name.appendChild(nm);
  if (e.is_agent) name.appendChild(agentTag(false, e.kind));
  card.appendChild(name);

  // Per-viewer names (#577), people only: when I call them something of my
  // own, their published name shows beneath; a fresh rename of theirs offers
  // the keep/adopt choice; and "Change the name you see" edits my name for
  // them (clearing it follows their published name again).
  if (!e.is_agent && uid !== myUserId && e.public_key) {
    const nickArea = document.createElement("div");
    nickArea.className = "nick-area";
    // The card's name/notice lines change under AT users' feet as they choose —
    // a polite live region announces the outcome without stealing focus.
    nickArea.setAttribute("role", "status");
    card.appendChild(nickArea);
    // synced=false appends an inline "still syncing" line — a failed save is
    // applied locally and retries, but must never read as a clean success.
    const paintNick = (focusEdit, synced = true) => {
      nickArea.textContent = "";
      nm.textContent = displayNameFor(nicknames[uid], e.label) || "Someone";
      const nick = nicknames[uid];
      const notice = renameNotice(nick, e.label);
      if (notice) {
        const row = document.createElement("p");
        row.className = "rename-note";
        row.appendChild(renameLine(notice));
        const choose = async (keepMine) => paintNick(true, await resolveRename(uid, keepMine));
        for (const b of renameChoices(notice, choose)) row.appendChild(b);
        nickArea.appendChild(row);
      } else if (nick && nick.name && e.label && e.label !== nick.name) {
        const p = document.createElement("p");
        p.className = "sub";
        p.style.margin = "0";
        p.textContent = `Goes by ${e.label}`;
        nickArea.appendChild(p);
      }
      const edit = document.createElement("button");
      edit.className = "linkish";
      edit.textContent = "Change the name you see";
      edit.onclick = () => {
        nickArea.textContent = "";
        const input = document.createElement("input");
        input.type = "text";
        input.maxLength = 80;
        input.value = displayNameFor(nick, e.label);
        input.className = "eleven-input nick-input";
        input.placeholder = e.label || "";
        input.setAttribute("aria-label", "Your name for them");
        const row = document.createElement("div");
        row.className = "row";
        const save = document.createElement("button");
        save.textContent = "Save";
        save.onclick = async () => {
          const v = input.value.trim();
          // Typing their published name back = no override to keep.
          paintNick(true, await setNickname(uid, v === e.label ? "" : v));
        };
        const cancel = document.createElement("button");
        cancel.className = "secondary";
        cancel.textContent = "Cancel";
        cancel.onclick = () => paintNick(true);
        input.onkeydown = (ev) => {
          if (ev.key === "Enter") (ev.preventDefault(), save.onclick());
          // stopPropagation: Escape here cancels the edit, not the whole sheet
          // (modal() closes on a document-level Escape otherwise).
          if (ev.key === "Escape") (ev.stopPropagation(), paintNick(true));
        };
        row.appendChild(save);
        row.appendChild(cancel);
        nickArea.appendChild(input);
        nickArea.appendChild(row);
        input.focus();
        input.select();
      };
      nickArea.appendChild(edit);
      if (!synced) {
        const warn = document.createElement("p");
        warn.className = "sub";
        warn.style.margin = "2px 0 0";
        warn.textContent = "Couldn't reach the server just now — saved here, still syncing.";
        nickArea.appendChild(warn);
      }
      // Save/Cancel/Escape destroy the control that held focus; hand it to the
      // edit button so keyboard focus never drops out of the sheet's Tab trap.
      if (focusEdit) edit.focus();
    };
    paintNick();
  }

  const blurb = e.is_agent ? e.description : e.about;
  if (blurb) {
    const p = document.createElement("p");
    p.className = "sub";
    p.style.cssText = "text-align:center;white-space:pre-wrap;margin:8px 0 4px";
    p.textContent = blurb;
    card.appendChild(p);
  }

  // The person's access levels, as chips. Level names are plaintext space
  // policy already listed to every member by /api/tiers, so this surfaces
  // what the roster view exposes — no new disclosure. Populated from a fresh
  // fetch (the cache can lag a just-made level); hidden until there's one.
  if (!e.is_agent) {
    const chips = document.createElement("div");
    chips.className = "level-chips";
    card.appendChild(chips);
    loadTiers().then(() => {
      const mine = tiers.filter((tt) => (tt.members || []).includes(uid));
      for (const tt of mine) {
        const chip = document.createElement("span");
        chip.className = "level-chip";
        chip.textContent = tt.name;
        chips.appendChild(chip);
      }
    });
  }

  // Message them — the card's action when it was reached from somewhere other
  // than their DM (the member sheet, a mention). Inside their DM it's noise —
  // and on someone you've blocked it's a contradiction (Unblock is below).
  const dm = existingDM(uid);
  if (uid !== myUserId && !(dm && dm.id === activeId) && !blockedPeople.has(uid)) {
    const row = document.createElement("div");
    row.className = "row";
    row.style.cssText = "justify-content:center;margin-top:14px";
    const msg = document.createElement("button");
    msg.textContent = `Message ${displayNameFor(nicknames[uid], e.label) || "them"}`;
    msg.onclick = async () => {
      // Their DM door may be closed (issue #578) — say so on the button
      // itself instead of closing the card over a silent failure.
      msg.disabled = true;
      const refused = (await openOrCreateDM(uid)) === false;
      if (refused) {
        msg.textContent = "They're not accepting messages";
        return;
      }
      backdrop.remove();
    };
    row.appendChild(msg);
    card.appendChild(row);
  }

  // Mute them (issue #578) — their messages in shared chats fold to a quiet
  // stub and never notify. Private: they don't find out, and the server can't
  // read the muted set either. Honest copy: they stop appearing to YOU.
  if (uid !== myUserId) {
    const modRow = document.createElement("div");
    modRow.className = "row";
    modRow.style.cssText = "justify-content:center;margin-top:10px";
    const muteBtn = document.createElement("button");
    muteBtn.className = "secondary";
    const paintMute = () => {
      muteBtn.textContent = mutedPeople.has(uid)
        ? `Unmute ${displayNameFor(nicknames[uid], e.label) || "them"}`
        : `Mute ${displayNameFor(nicknames[uid], e.label) || "them"}`;
    };
    paintMute();
    muteBtn.onclick = () => {
      setPersonMuted(uid, !mutedPeople.has(uid));
      paintMute();
    };
    modRow.appendChild(muteBtn);
    // Report them (issue #578) — the same sheet a message long-press opens,
    // minus the quoted message.
    if (!e.is_agent) {
      const reportBtn = document.createElement("button");
      reportBtn.className = "secondary";
      reportBtn.textContent = `Report ${displayNameFor(nicknames[uid], e.label) || "them"}`;
      reportBtn.onclick = () => {
        backdrop.remove();
        openReportSheet({ uid });
      };
      modRow.appendChild(reportBtn);
    }
    card.appendChild(modRow);

    // Block (issue #578): mute + end the DM + server-enforced no new contact
    // — no new DMs, no adding each other to groups. They're never told.
    if (!e.is_agent) {
      const blockRow = document.createElement("div");
      blockRow.className = "row";
      blockRow.style.cssText = "justify-content:center;margin-top:10px;flex-direction:column;align-items:center;gap:6px";
      const blockBtn = document.createElement("button");
      const blockNote = document.createElement("div");
      blockNote.className = "field-note";
      blockNote.style.textAlign = "center";
      const paintBlock = () => {
        const on = blockedPeople.has(uid);
        blockBtn.className = on ? "secondary" : "danger";
        blockBtn.textContent = on
          ? `Unblock ${displayNameFor(nicknames[uid], e.label) || "them"}`
          : `Block ${displayNameFor(nicknames[uid], e.label) || "them"}`;
        blockNote.textContent = on
          ? "Unblocking makes contact possible again — nothing reopens by itself."
          : "Blocking mutes them, ends your direct messages, and stops new contact both ways. They won't be told.";
      };
      paintBlock();
      blockBtn.onclick = async () => {
        blockBtn.disabled = true;
        const ok = await setPersonBlocked(uid, !blockedPeople.has(uid));
        blockBtn.disabled = false;
        if (!ok) {
          blockNote.textContent = "Couldn't save — try again.";
          return;
        }
        paintBlock();
      };
      blockRow.append(blockBtn, blockNote);
      card.appendChild(blockRow);
    }
  }
}

// A DM partner renamed themself while I hold my own name for them (#577): a
// slim inline row between the header and the feed — occupying layout space,
// never floating — offering the choice once. Clears itself when there's
// nothing to ask (no nickname, acknowledged, or not a DM; the person's profile
// card — today opened from your DM's header — shows the same choice).
function updateRenameBanner(t) {
  // Never inside a native webview: the rename prompt is native chrome's job
  // there (RenameBanner.swift), and the embed can't persist a choice anyway
  // (no userPriv — a tap would fake-succeed and desync from native).
  if (embed) return;
  const view = document.getElementById("thread-view");
  if (!view) return;
  let bar = document.getElementById("rename-banner");
  let notice = null;
  let other = null;
  if (t && t.kind === "dm") {
    other = (t.members || []).find((uid) => uid !== myUserId);
    const e = roster.find((x) => x.user_id === other);
    notice = renameNotice(nicknames[other], e && e.label);
  }
  if (!notice) {
    if (bar) bar.remove();
    return;
  }
  if (!bar) {
    bar = document.createElement("div");
    bar.id = "rename-banner";
    bar.className = "rename-banner";
    // A polite live region: the row appears mid-conversation, so AT users are
    // told the choice exists without focus being stolen from the composer.
    bar.setAttribute("role", "status");
    view.insertBefore(bar, document.getElementById("app-surface"));
  }
  bar.textContent = "";
  bar.appendChild(renameLine(notice));
  // Choosing removes the bar (and the focused button with it) — hand focus to
  // the composer so keyboard users aren't dropped onto <body>.
  const choose = async (keepMine) => {
    await resolveRename(other, keepMine);
    const box = view.querySelector(".chatapp-root .composer .composer-input") || document.getElementById("text");
    if (box) box.focus();
  };
  for (const b of renameChoices(notice, choose)) bar.appendChild(b);
}

// "<from> now goes by <to>" with the two NAMES carrying the weight — the
// emphasis encodes which words matter; the sentence around them stays plain.
function renameLine(notice) {
  const msg = document.createElement("span");
  msg.className = "rename-msg";
  const from = document.createElement("span");
  from.className = "rename-name";
  from.textContent = notice.from;
  const to = document.createElement("span");
  to.className = "rename-name";
  to.textContent = notice.to;
  msg.appendChild(from);
  msg.appendChild(document.createTextNode(" now goes by "));
  msg.appendChild(to);
  return msg;
}

// The keep/adopt pair, in the app's one-tap-decision shape (action chips).
// choose(keepMine) resolves; both surfaces (banner + profile card) share this.
function renameChoices(notice, choose) {
  const use = document.createElement("button");
  use.className = "action-chip";
  use.textContent = `Use ${notice.to}`;
  use.onclick = () => choose(false);
  const keep = document.createElement("button");
  keep.className = "action-chip";
  keep.textContent = `Keep ${notice.from}`;
  keep.onclick = () => choose(true);
  return [use, keep];
}

// The group info incl. the space description — plaintext branding-adjacent
// metadata like the admin name/email, member-gated on /api/group. On a sealed
// instance the readable values come from the decrypted branding blob.
async function fetchSpaceInfo() {
  const g = await (await fetch(`/api/group?token=${encodeURIComponent(session.token)}`)).json();
  if (g.sealed && sealedBranding) {
    g.name = sealedBranding.name || "";
    g.admin_name = sealedBranding.admin_name || "";
    g.admin_email = sealedBranding.admin_email || "";
    g.description = sealedBranding.description || "";
  }
  return { g, about: g.description || "" };
}

// "About this space": the group name, its free-text description, and who runs
// it. The description is admin-authored, plaintext like the group name — it
// also greets invitees on the join card. Role-admins edit it here (their
// device token passes the admin API); it's editable from /admin too.
async function showSpaceInfo() {
  const backdrop = modal();
  const card = backdrop.querySelector(".sheet");
  const h = document.createElement("h2");
  h.textContent = document.title; // carries the substituted group name
  card.appendChild(h);

  let info = { g: {}, about: "" };
  try {
    info = await fetchSpaceInfo();
  } catch {}

  const meEntry = roster.find((x) => x.user_id === myUserId);
  const canEdit = !!(meEntry && meEntry.role === "admin");

  if (canEdit) {
    const lbl = document.createElement("label");
    lbl.className = "field-label";
    lbl.textContent = "Description";
    const ta = document.createElement("textarea");
    ta.rows = 4;
    ta.maxLength = 500;
    ta.placeholder = "What is this space? Members and the people they invite can read this.";
    ta.value = info.about;
    card.appendChild(lbl);
    card.appendChild(ta);
    const note = document.createElement("p");
    note.className = "sub";
    card.appendChild(note);
    const foot = document.createElement("div");
    foot.className = "sheet-foot";
    const cancel = document.createElement("button");
    cancel.className = "secondary";
    cancel.textContent = "Cancel";
    cancel.onclick = () => backdrop.remove();
    const save = document.createElement("button");
    save.textContent = "Save";
    save.onclick = async () => {
      save.disabled = true;
      try {
        const r = await fetch("/api/group-description", {
          method: "POST",
          headers: { Authorization: "Bearer " + session.token, "Content-Type": "application/json" },
          body: JSON.stringify({ description: ta.value.trim().slice(0, 500) }),
        });
        if (!r.ok) throw new Error("save failed");
        backdrop.remove();
      } catch {
        note.textContent = "Couldn't save — try again.";
        save.disabled = false;
      }
    };
    foot.appendChild(cancel);
    foot.appendChild(save);
    card.appendChild(foot);
  } else {
    const p = document.createElement("p");
    p.className = "sub";
    p.style.whiteSpace = "pre-wrap"; // the description keeps its line breaks
    p.textContent = info.about || "No description yet.";
    card.appendChild(p);
  }

  // Who runs the space (member-gated fields; empty until the admin sets them).
  const who = info.g.admin_name || "";
  const mail = info.g.admin_email || "";
  if (who || mail) {
    const run = document.createElement("p");
    run.className = "sub";
    run.textContent = "Run by " + (who || mail) + (who && mail ? ` (${mail})` : "");
    card.appendChild(run);
  }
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
  // Announce the removal as a centered action line ("Paul removed Bob"). We stay a
  // member, so no echo race — but send before loadThreads so it goes out while the
  // thread state is still intact.
  await announceRemove(id, [uid]);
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

// End the open DM for both people (issue #578): it drops off both lists and
// the server refuses new messages until someone reopens it. Stronger than
// Close chat (which quietly returns on activity) and explicitly mutual — hence
// the confirm.
async function endConversation() {
  const id = activeId;
  const t = threads.find((x) => x.id === id);
  if (!t || t.kind !== "dm") return;
  if (!confirm("End this conversation? It closes for both of you, and no new messages can be sent unless someone reopens it.")) return;
  try {
    const r = await fetch(`/api/threads/${encodeURIComponent(id)}/close-dm`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token }),
    });
    if (!r.ok) throw new Error("server");
  } catch {
    return; // nothing changed server-side; leave the chat as it was
  }
  dmClosed[id] = true;
  hidden[id] = true;
  stashFeed(id);
  activeId = null;
  localStorage.removeItem(ACTIVE_KEY);
  renderThreadList();
  document.getElementById("thread-view").classList.add("hidden");
  document.getElementById("thread-empty").classList.remove("hidden");
  showList();
}

// Mute/unmute the open chat: no notifications and no unread dot while muted;
// messages still arrive normally. Per-user, synced across your devices — the
// server just skips pushing to you for this thread.
function toggleMute() {
  const id = activeId;
  if (!id) return;
  muted[id] = !muted[id];
  fetch(`/api/threads/${encodeURIComponent(id)}/muted`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ token: session.token, muted: muted[id] }),
  }).catch(() => {});
  document.getElementById("thread-mute").textContent = muted[id] ? "Unmute chat" : "Mute chat";
  renderThreadList();
  syncThreadKeysToSW(); // the SW's own muted check (belt to the server's braces)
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
    const matches = candidates.filter((x) => rosterMatches(x, q));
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
    // And the same bots gate: off hides the helpers here too.
    const people = matches.filter((e) => !e.is_agent);
    const helpers = ENABLE_BOTS ? matches.filter((e) => e.is_agent) : [];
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
      const added = [];
      for (const uid of selected) {
        const e = roster.find((x) => x.user_id === uid);
        const wrapped = await wrapThreadKey(b64, e.public_key);
        const r = await fetch(`/api/threads/${encodeURIComponent(activeId)}/members`, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ token: session.token, user_id: uid, wrapped }),
        });
        if (!r.ok) throw new Error("server");
        added.push(uid);
      }
      // Announce the additions in the thread as a centered action line. We pass
      // user ids (not names) so each member sees it from their own view — a
      // newcomer reads "Paul added you and Bob".
      if (added.length) await announceJoin(activeId, added);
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

// manageGroupApps adds or removes a trusted first-party app in the open group
// (⋮ → Add apps): a sheet of the group-capable apps, each with an Add / Remove
// action. The choice is an EVENT in the group's encrypted log (groupapps.add /
// .remove) — every member folds it, so the header widget bar appears for the
// whole group and the act shows as an action line in the conversation. The
// server never learns which app was added, or that one was. Any member can add
// or remove, like adding people.
function manageGroupApps() {
  const t = threads.find((x) => x.id === activeId);
  if (!t || t.kind !== "group") return;
  const tid = activeId;
  const backdrop = modal();
  const card = backdrop.querySelector(".sheet");
  const h = document.createElement("h2");
  h.textContent = "Apps";
  card.appendChild(h);
  const sub = document.createElement("p");
  sub.className = "sub";
  sub.textContent = "An app added here is shared — everyone in the group sees it beside the chat.";
  card.appendChild(sub);
  const candidates = groupCapableApps();
  if (!candidates.length) {
    const p = document.createElement("p");
    p.className = "sub";
    p.textContent = "No apps can be added to groups yet.";
    card.appendChild(p);
    return;
  }
  const added = new Set(groupAppsFor(tid).map((a) => a.name));
  const list = document.createElement("div");
  list.className = "pick-list";
  card.appendChild(list);
  for (const app of candidates) {
    const row = document.createElement("div");
    row.className = "list-row static";
    const av = document.createElement("span");
    av.className = "avatar app-avatar";
    appGlyphInto(av, app);
    const body = document.createElement("span");
    body.style.cssText = "flex:1;min-width:0;";
    const nm = document.createElement("span");
    nm.textContent = app.title || app.name;
    body.appendChild(nm);
    if (app.blurb) {
      const bl = document.createElement("span");
      bl.className = "helper-desc";
      bl.textContent = app.blurb;
      body.appendChild(bl);
    }
    const btn = document.createElement("button");
    const isAdded = added.has(app.name);
    btn.textContent = isAdded ? "Remove" : "Add";
    if (isAdded) btn.className = "secondary";
    btn.onclick = async () => {
      btn.disabled = true;
      const ok = await emitAppEvent(tid, { type: isAdded ? "groupapps.remove" : "groupapps.add", app: app.name });
      if (!ok) {
        // Socket down — nothing sent; let them retry rather than lie.
        btn.disabled = false;
        btn.textContent = "Couldn't send — try again";
        return;
      }
      // The echo folds the change for everyone (us included) and refreshes the
      // widget bar live — the sheet's job is done.
      backdrop.remove();
    };
    row.append(av, body, btn);
    list.appendChild(row);
  }
}

// Set a group photo: downscaled, encrypted with the THREAD key (so only members
// can see it), uploaded, and pointed at via the thread's avatar_blob.
async function leaveGroup() {
  // Capture the thread up front: announceLeave awaits, and activeId is mutable
  // module state — the user could navigate away mid-leave, so every step below
  // must target this id, not whatever's active by the time the await resolves.
  const id = activeId;
  const t = threads.find((x) => x.id === id);
  if (!t || t.kind !== "group") return;
  if (!confirm(`Leave "${threadName[id] || "this group"}"? You won't get new messages.`)) return;
  // Leave a parting "Paul left" action line — sent (and confirmed stored) while
  // we're still a member, since the server drops our posts the moment we leave.
  // Best-effort: a cosmetic line must never block or abort the actual leave.
  await announceLeave(id).catch(() => {});
  try {
    const r = await fetch(`/api/threads/${encodeURIComponent(id)}/leave`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token }),
    });
    if (!r.ok) throw new Error("server");
  } catch {
    return alert("Couldn't leave the group. Try again.");
  }
  threads = threads.filter((x) => x.id !== id);
  delete threadKeys[id];
  storeClearThread(id).catch(() => {}); // a left thread keeps no local rows (#457)
  searchIdx.dropThread(id); // …and stops matching in search (#586)
  if (activeId === id) {
    activeId = null;
    localStorage.removeItem(ACTIVE_KEY); // the thread we were in is gone
    document.getElementById("thread-view").classList.add("hidden");
    document.getElementById("thread-empty").classList.remove("hidden");
    showList();
  }
  renderThreadList();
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

// startMode ("group" | "invite") opens the sheet straight in that view — the ⌘K
// palette's "New group" / "Invite someone" land there directly. Anything else
// (including the click event the ＋ button passes) starts at "people".
function showNewChat(startMode) {
  // Only joined connections can be picked for a new DM/group. Keyless entries are
  // pending invitees who haven't joined yet — they already have their own chat.
  const others = roster.filter((e) => e.user_id !== myUserId && e.public_key);
  const backdrop = modal();
  const card = backdrop.querySelector(".sheet");

  // Run a createThread promise, then close the sheet and open the new thread.
  // A failure with one of OUR reasons (a friendly-flagged error — see
  // friendlyError) renders it inline in the sheet, occupying layout space
  // (#786) — the button's generic "try again" hid genuinely different
  // problems ("still setting up" vs a network blip) behind one label.
  const go = async (promise, btn) => {
    btn.disabled = true;
    const stale = card.querySelector(".sheet-error");
    if (stale) stale.remove();
    try {
      const id = await promise;
      backdrop.remove();
      await loadThreads();
      renderThreadList();
      openThread(id);
    } catch (e) {
      console.error(e);
      btn.disabled = false;
      if (e && e.friendly && e.message) {
        const note = document.createElement("p");
        note.className = "sheet-error";
        note.setAttribute("role", "alert");
        note.textContent = e.message;
        btn.closest(".sheet-foot").before(note);
        btn.textContent = "Try again";
      } else {
        btn.textContent = "Couldn't start — try again";
      }
    }
  };

  // Apps (To-do, Reminders, …) share the ONE scrollable list with people and
  // helpers, as their own "Apps" group. They aren't roster members you DM,
  // though: tapping one opens (or reopens) its personal app-thread via
  // resolveAppThread, never createThread. matchingApps filters the registry's
  // scope:"personal" set by the same query as the people search.
  //
  // An app may gate on a connected service (`requiresService`): DNSimple's app
  // only "installs" once you've linked DNSimple. We learn the linked set from
  // /api/connected; until it arrives (or if the fetch fails) gated apps stay
  // hidden — no flash of a not-yet-usable app — then we re-render.
  let connectedServices = null; // null = unknown yet; a Set once loaded
  fetch(`/api/connected?token=${encodeURIComponent(session.token)}`)
    .then((r) => (r.ok ? r.json() : { services: [] }))
    .then((j) => {
      connectedServices = new Set(j.services || []);
      render(currentMode);
    })
    .catch(() => (connectedServices = new Set()));
  // The apps gate empties this (both the picker's Apps section and the
  // no-connections fallback list go through here); existing app THREADS still
  // open from the sidebar — only the entry point for new ones hides.
  const matchingApps = (q) =>
    !ENABLE_APPS
      ? []
      : personalApps().filter(
          (a) =>
            (a.title || a.name).toLowerCase().includes(q) &&
            (!a.requiresService || (connectedServices && connectedServices.has(a.requiresService))),
        );
  // The Admin app is system-scope (deliberately absent from personalApps), but
  // admins get its row in the Apps section all the same — the discoverable way
  // in, beyond the /admin command. Null for everyone else. Deliberately exempt
  // from the apps gate: Admin is how an admin switches apps back on.
  const adminApp = isAdmin() ? { name: "admin", title: "Admin", glyph: "🛠️", logo: ICON_WRENCH } : null;
  const adminMatches = (q) => !!adminApp && adminApp.title.toLowerCase().includes(q);
  const addAppRow = (listEl, app) => {
    const b = document.createElement("button");
    b.className = "list-row";
    const g = document.createElement("span");
    g.className = "avatar app-avatar";
    appGlyphInto(g, app);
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
  let currentMode = "people"; // tracked so the async connected-fetch can re-render in place
  const render = (mode) => {
    currentMode = mode;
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
const disc = document.createElement("button");
      disc.className = "linkish";
      disc.textContent = "Discover";
      disc.onclick = () => {
        backdrop.remove();
        showDiscover();
      };
      head.appendChild(disc);
      if (inviteAllowed()) {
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
      // Cohort invites, right where people actually invite. The select lives
      // in the DOM from the start (keeping its place between the name field
      // and the buttons) but populates from a FRESH fetch — the module `tiers`
      // cache can lag a level just created in the Admin app, or another
      // member's change this session. Hidden until it has an option.
      const inviteTierSel = document.createElement("select");
      inviteTierSel.className = "sheet-input";
      inviteTierSel.setAttribute("aria-label", "Access level for this invite");
      inviteTierSel.style.display = "none";
      card.appendChild(inviteTierSel);
      loadTiers().then(() => {
        const meEntry = roster.find((e) => e.user_id === myUserId);
        const isAdmin = !!(meEntry && meEntry.role === "admin");
        // The flat-group rule applied to levels: you can bring someone into a
        // level you're IN (you hold its key already); admins mint for any
        // level. The server enforces the same line.
        const usableLevels = tiers.filter((t) => !t.key_lost && (isAdmin || t.mine));
        if (!usableLevels.length) return;
        const none = document.createElement("option");
        none.value = "";
        none.textContent = "No access level";
        inviteTierSel.appendChild(none);
        for (const t of usableLevels) {
          const o = document.createElement("option");
          o.value = t.id;
          o.textContent = `Add them to ${t.name}`;
          inviteTierSel.appendChild(o);
        }
        inviteTierSel.style.display = "";
      });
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
      create.onclick = () =>
        go(inviteSomeone(who.value.trim(), (inviteTierSel && inviteTierSel.value) || ""), create);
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
      if (inviteAllowed()) {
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
      if (apps.length || adminApp) {
        const list = document.createElement("div");
        list.className = "pick-list";
        list.appendChild(pickerSection("Apps"));
        for (const app of apps) addAppRow(list, app);
        if (adminApp) addAppRow(list, adminApp);
        card.appendChild(list);
      }
      return;
    }

    let nameInput, openCb, tierSel, defaultCb;
    if (mode === "group") {
      nameInput = document.createElement("input");
      nameInput.placeholder = "Group name (optional)";
      nameInput.maxLength = 60;
      nameInput.className = "sheet-input";
      card.appendChild(nameInput);
      // Open community group: any member can find it in Discover and join
      // without an invite. Needs the instance key (it carries the group key to
      // future joiners) — until that arrives the choice simply isn't offered,
      // matching how photos wait for the same key.
      if (instanceKey) {
        const row = document.createElement("label");
        row.className = "opt-row";
        openCb = document.createElement("input");
        openCb.type = "checkbox";
        if (startMode === "open-group") openCb.checked = true;
        const txt = document.createElement("span");
        txt.textContent = "Open group";
        const desc = document.createElement("span");
        desc.className = "opt-desc";
        desc.textContent = "Anyone in this space can find it under Discover and join.";
        txt.appendChild(desc);
        row.appendChild(openCb);
        row.appendChild(txt);
        card.appendChild(row);
        // Gate the group to an access level — offered only for levels whose
        // key this device holds (the open_key is wrapped under it).
        const myLevels = tiers.filter((t) => t.mine && tierKeyB64[t.id]);
        if (myLevels.length) {
          tierSel = document.createElement("select");
          tierSel.className = "sheet-input";
          tierSel.setAttribute("aria-label", "Who can find and join");
          const all = document.createElement("option");
          all.value = "";
          all.textContent = "Everyone in this space";
          tierSel.appendChild(all);
          for (const t of myLevels) {
            const o = document.createElement("option");
            o.value = t.id;
            o.textContent = `Only ${t.name}`;
            tierSel.appendChild(o);
          }
          tierSel.style.display = openCb.checked ? "" : "none";
          openCb.addEventListener("change", () => {
            tierSel.style.display = openCb.checked ? "" : "none";
          });
          card.appendChild(tierSel);
        }
        // Admins can make an open group one that new members auto-join
        // (a #general). Admin-only, and only while open + ungated (a gated
        // group can't be default — the server refuses; a newcomer holds no
        // level yet). Mirrors the Edit-group toggle.
        const meEntry = roster.find((e) => e.user_id === myUserId);
        if (meEntry && meEntry.role === "admin") {
          const drow = document.createElement("label");
          drow.className = "opt-row";
          defaultCb = document.createElement("input");
          defaultCb.type = "checkbox";
          const dtxt = document.createElement("span");
          dtxt.textContent = "New members join automatically";
          const ddesc = document.createElement("span");
          ddesc.className = "opt-desc";
          ddesc.textContent = "Everyone who joins the space starts in this group.";
          dtxt.appendChild(ddesc);
          drow.appendChild(defaultCb);
          drow.appendChild(dtxt);
          card.appendChild(drow);
          const syncDefault = () => {
            const gated = tierSel && tierSel.value;
            const on = openCb.checked && !gated;
            drow.style.display = on ? "" : "none";
            if (!on) defaultCb.checked = false;
          };
          syncDefault();
          openCb.addEventListener("change", syncDefault);
          if (tierSel) tierSel.addEventListener("change", syncDefault);
        }
      }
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
    // An open group may start with just its creator (others join via
    // Discover); a closed group still needs at least one other member.
    const updateCreate = () => {
      create.disabled = selected.size === 0 && !(openCb && openCb.checked);
    };
    if (openCb) openCb.onchange = updateCreate;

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
            updateCreate();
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
      const people = others.filter((e) => !e.is_agent && rosterMatches(e, q));
      // Bots off empties the Helpers section — existing bot DMs stay in the
      // sidebar; only starting new ones hides.
      const helpers = ENABLE_BOTS ? others.filter((e) => e.is_agent && rosterMatches(e, q)) : [];
      const apps = mode === "people" ? matchingApps(q) : [];
      const showAdmin = mode === "people" && adminMatches(q);
      if (!people.length && !helpers.length && !apps.length && !showAdmin) {
        const p = document.createElement("p");
        p.className = "sub";
        p.style.padding = "12px 28px";
        p.textContent = "No matches.";
        list.appendChild(p);
        return;
      }
      if (people.length && (helpers.length || apps.length || showAdmin)) list.appendChild(pickerSection("People"));
      for (const e of people) addRow(e);
      if (helpers.length) list.appendChild(pickerSection("Helpers"));
      for (const e of helpers) addRow(e);
      if (apps.length || showAdmin) list.appendChild(pickerSection("Apps"));
      for (const app of apps) addAppRow(list, app);
      if (showAdmin) addAppRow(list, adminApp);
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
      updateCreate(); // pre-ticked Open (Discover's empty state) starts enabled
      create.onclick = () =>
        go(
          createThread([...selected], {
            group: true,
            name: nameInput.value.trim(),
            open: !!(openCb && openCb.checked),
            openTier: (openCb && openCb.checked && tierSel && tierSel.value) || "",
            default: !!(defaultCb && defaultCb.checked),
          }),
          create,
        );
      foot.appendChild(cancel);
      foot.appendChild(create);
      card.appendChild(foot);
    }
  };
  // Honour a requested start view only when it's usable, else fall back.
  let start = "people";
  if (startMode === "group" && others.length) start = "group";
  // "open-group" (Discover's empty state) works even with nobody else joined
  // yet — an open group may start with just its creator.
  if (startMode === "open-group") start = "group";
  if (startMode === "invite" && inviteAllowed()) start = "invite";
  render(start);
}

// Discover (⌘K → "Discover groups", or the new-chat sheet): the community
// directory of open groups — join any of them on the spot. Each row's name
// decrypts via its open_key + the instance key, so the whole directory is
// readable by any member and by nobody else (the server sees only blobs).
// Membership: the member's paid-access-levels surface. Their current
// subscription (with the dated "renews / ends on" line — the reassuring
// heart), plus any levels they can subscribe to. Reachable from Edit profile
// and ⌘K when the space sells any level or the member already subscribes.
// Anti-dark-pattern: cancel is a plain, equal-weight action and always states
// the exact keep-until date; price + interval are shown before any commitment.
async function showMembership() {
  const backdrop = modal();
  const card = backdrop.querySelector(".sheet");
  const head = document.createElement("div");
  head.className = "sheet-head";
  const h = document.createElement("h2");
  h.textContent = "Membership";
  head.appendChild(h);
  card.appendChild(head);

  const status = statusLineEl();
  card.appendChild(status);

  const paint = async () => {
    await loadTiers();
    // Clear everything below the header + status line.
    while (status.nextSibling) status.nextSibling.remove();

    const sellable = tiers.filter((t) => t.price_cents > 0);
    const subscribed = tiers.filter((t) => t.status); // active | past_due | canceled
    if (!sellable.length && !subscribed.length) {
      const p = document.createElement("p");
      p.className = "membership-note";
      p.textContent = "This space doesn't offer paid access levels.";
      card.appendChild(p);
      return;
    }

    const note = document.createElement("p");
    note.className = "membership-note";
    note.textContent = "Subscriptions are handled securely by Stripe. You can change or cancel anytime.";
    card.appendChild(note);

    const busy = (btn, fn) => async () => {
      btn.disabled = true;
      const prev = btn.textContent;
      btn.textContent = "…";
      const res = await fn();
      if (res && res.url) {
        location.href = res.url; // hosted checkout / billing portal
        return;
      }
      btn.disabled = false;
      btn.textContent = prev;
      if (res) {
        flash(status, "Done.");
        await paint();
      } else {
        flash(status, "Something went wrong — try again.");
      }
    };

    // ---- Your subscription (current state) --------------------------------
    for (const t of subscribed) {
      const box = document.createElement("div");
      box.className = "plan-card current";
      const hd = document.createElement("div");
      hd.className = "plan-head";
      const nm = document.createElement("span");
      nm.className = "plan-name";
      nm.textContent = t.name;
      hd.appendChild(nm);
      const pr = levelPrice(t);
      if (pr) {
        const price = document.createElement("span");
        price.className = "plan-price";
        price.textContent = pr.text;
        const per = document.createElement("span");
        per.className = "per";
        per.textContent = " / " + pr.per;
        price.appendChild(per);
        hd.appendChild(price);
      }
      box.appendChild(hd);

      // The dated status line — icon (shape) + words, never colour alone.
      const st = document.createElement("div");
      st.className = "plan-state";
      const dot = document.createElement("span");
      dot.className = "dot";
      st.appendChild(dot);
      const txt = document.createElement("span");
      if (t.status === "active") {
        txt.textContent = t.paid_until ? `Renews on ${billingDate(t.paid_until)}` : "Active";
      } else if (t.status === "past_due") {
        st.classList.add("warn");
        dot.textContent = "";
        const warn = document.createElement("span");
        warn.setAttribute("aria-hidden", "true");
        warn.textContent = "⚠ ";
        st.replaceChild(warn, dot);
        txt.textContent = `Payment didn't go through — access ends ${billingDate(t.grace_deadline)} unless it's fixed.`;
      } else {
        // canceled / ending
        txt.textContent = `Your access ends on ${billingDate(t.grace_deadline || t.paid_until)}.`;
      }
      st.appendChild(txt);
      box.appendChild(st);

      const acts = document.createElement("div");
      acts.className = "plan-actions";
      if (t.status === "active") {
        // Change level (to another sellable level), Cancel, Manage billing.
        const others = sellable.filter((x) => x.id !== t.id);
        if (others.length) {
          const chg = pillBtn("Change level", true);
          chg.onclick = () => showChangeLevel(t, others, paint, status);
          acts.appendChild(chg);
        }
        const cancel = pillBtn("Cancel", true);
        cancel.onclick = () => confirmCancel(t, paint, status);
        acts.appendChild(cancel);
      } else if (t.status === "past_due") {
        const fix = pillBtn("Update payment", false);
        fix.onclick = busy(fix, () => levelPortal(t.id));
        acts.appendChild(fix);
      } else {
        // ending — offer to resume (un-cancels the same subscription, no new charge).
        const resume = pillBtn("Resume", false);
        resume.onclick = busy(resume, () => resumeLevelSub(t.id));
        acts.appendChild(resume);
      }
      const manage = pillBtn("Manage billing", true);
      manage.onclick = busy(manage, () => levelPortal(t.id));
      acts.appendChild(manage);
      box.appendChild(acts);
      card.appendChild(box);
    }

    // ---- Levels you can subscribe to --------------------------------------
    const canSubscribe = sellable.filter((t) => !t.status);
    if (canSubscribe.length) {
      if (subscribed.length) {
        const sec = document.createElement("div");
        sec.className = "membership-sec";
        sec.textContent = "Other access levels";
        card.appendChild(sec);
      }
      for (const t of canSubscribe) {
        const box = document.createElement("div");
        box.className = "plan-card";
        const hd = document.createElement("div");
        hd.className = "plan-head";
        const nm = document.createElement("span");
        nm.className = "plan-name";
        nm.textContent = t.name;
        hd.appendChild(nm);
        const pr = levelPrice(t);
        const price = document.createElement("span");
        price.className = "plan-price";
        price.textContent = pr.text;
        const per = document.createElement("span");
        per.className = "per";
        per.textContent = " / " + pr.per;
        price.appendChild(per);
        hd.appendChild(price);
        box.appendChild(hd);
        const acts = document.createElement("div");
        acts.className = "plan-actions";
        const sub = pillBtn("Subscribe", false);
        sub.onclick = busy(sub, () => subscribeToLevel(t.id));
        acts.appendChild(sub);
        box.appendChild(acts);
        card.appendChild(box);
      }
    }
  };
  await paint();
}

// A quiet pill button; loud=accent (the one prominent action), else the quiet
// variant. Reuses the .pill-btn vocabulary from Discover.
function pillBtn(label, quiet) {
  const b = document.createElement("button");
  b.className = "pill-btn" + (quiet ? " quiet" : "");
  b.textContent = label;
  return b;
}

// A small inline status line (reused across the membership flows).
function statusLineEl() {
  const p = document.createElement("div");
  p.className = "admin-status";
  p.setAttribute("role", "status");
  p.style.cssText = "min-height:18px;font-size:13px;color:var(--muted)";
  return p;
}

// Show a transient message in an inline status element (never a floating toast).
function flash(el, msg) {
  if (!el) return;
  el.textContent = msg;
  setTimeout(() => {
    if (el.textContent === msg) el.textContent = "";
  }, 2500);
}

// Cancel confirmation as a DATED PROMISE, not a threat: it names the exact day
// access continues to, so cancelling never feels like losing everything now.
function confirmCancel(t, repaint, status) {
  const until = billingDate(t.paid_until);
  const msg = until
    ? `You'll keep ${t.name} until ${until}. Cancel your subscription?`
    : `Cancel your ${t.name} subscription?`;
  if (!confirm(msg)) return;
  flash(status, "Cancelling…");
  cancelLevelSub(t.id).then((ok) => {
    flash(status, ok ? "Cancelled — you keep access until it ends." : "Couldn't cancel — try again.");
    repaint();
  });
}

// Change level: pick another sellable level; switches the subscription in place
// (Stripe prorates the difference).
function showChangeLevel(from, others, repaint, status) {
  const backdrop = modal();
  const card = backdrop.querySelector(".sheet");
  const h = document.createElement("h2");
  h.textContent = "Change level";
  card.appendChild(h);
  const note = document.createElement("p");
  note.className = "membership-note";
  note.textContent = `You're on ${from.name}. Switching adjusts your next bill for the difference.`;
  card.appendChild(note);
  for (const t of others) {
    const row = document.createElement("button");
    row.className = "list-row";
    const nm = document.createElement("span");
    nm.style.flex = "1";
    nm.textContent = t.name;
    const pr = levelPrice(t);
    const price = document.createElement("span");
    price.className = "plan-price";
    price.textContent = `${pr.text} / ${pr.per}`;
    row.append(nm, price);
    row.onclick = () => {
      if (!confirm(`Switch to ${t.name} (${pr.text} / ${pr.per})?`)) return;
      backdrop.remove();
      flash(status, "Switching…");
      changeLevelSub(from.id, t.id).then((ok) => {
        flash(status, ok ? "Switched." : "Couldn't switch — try again.");
        repaint();
      });
    };
    card.appendChild(row);
  }
  const foot = document.createElement("div");
  foot.className = "sheet-foot";
  const cancel = document.createElement("button");
  cancel.className = "secondary";
  cancel.textContent = "Back";
  cancel.onclick = () => backdrop.remove();
  foot.appendChild(cancel);
  card.appendChild(foot);
}

async function showDiscover() {
  const backdrop = modal();
  const card = backdrop.querySelector(".sheet");
  const head = document.createElement("div");
  head.className = "sheet-head";
  const h = document.createElement("h2");
  h.textContent = "Discover groups";
  head.appendChild(h);
  card.appendChild(head);
  const note = document.createElement("p");
  note.className = "sub";
  note.style.padding = "0 4px 6px";
  note.textContent = "Groups anyone in this space can join — no invite needed.";
  card.appendChild(note);

  let rows = [];
  try {
    const r = await (await fetch(`/api/threads/open?token=${encodeURIComponent(session.token)}`)).json();
    rows = r.threads || [];
  } catch (e) {
    console.error(e);
    note.textContent = "Couldn't load open groups — try again.";
    return;
  }
  if (!rows.length) {
    // An empty directory is an invitation: hand over the one action that
    // fills it (the button lands in the new-group sheet with Open pre-ticked).
    note.textContent = "No open groups here yet. Start one and it shows up for everyone in this space.";
    const start = document.createElement("button");
    start.textContent = "Start an open group";
    start.onclick = () => {
      backdrop.remove();
      showNewChat("open-group");
    };
    card.appendChild(start);
    return;
  }
  if (!instanceKey) {
    // Same key-pending state as photos: the instance key hasn't reached this
    // device yet, so the directory can't be decrypted (or joined usefully).
    note.textContent = "Waiting for your key to arrive — try again in a moment.";
    return;
  }

  const list = document.createElement("div");
  list.className = "pick-list";
  card.appendChild(list);
  await loadTiers(); // gate keys + level names for the rows below
  for (const row of rows) {
    // Row states: joined always wins (membership IS access — Open must work
    // even if we've since left the gate level); then locked to another level
    // (an honest lock — the name STAYS sealed, that's the feature); then
    // ours-but-the-key-hasn't-arrived.
    const joined = !!row.joined;
    const locked = !joined && row.open_tier && !row.eligible;
    const keyPending = !joined && !locked && row.open_tier && !tierKeys[row.open_tier];
    let name = row.tier_name ? `A group for ${row.tier_name}` : "Open group";
    if (!locked && !keyPending) {
      const src = row.open_tier ? tierKeys[row.open_tier] : instanceKey;
      if (src) {
        try {
          const key = await importKey((await decrypt(src, row.open_key)).k);
          if (row.name_blob) name = (await decrypt(key, row.name_blob)).name || name;
        } catch (e) {
          console.error("discover row", row.id, e);
          if (!joined) continue; // undecryptable AND unjoinable — don't offer it
        }
      }
    }
    const item = document.createElement("div");
    item.className = "list-row static";
    item.appendChild(avatarEl(name));
    const info = document.createElement("div");
    info.className = "discover-main";
    const title = document.createElement("div");
    title.textContent = name;
    const sub = document.createElement("span");
    sub.className = "helper-desc";
    const count = row.member_count === 1 ? "1 member" : `${row.member_count} members`;
    if (joined && row.open_tier && !row.eligible) {
      sub.textContent = `${count} · you're in, but no longer in ${row.tier_name || "its level"}`;
    } else if (locked) {
      sub.textContent = row.tier_name ? `${count} · for ${row.tier_name} only` : `${count} · limited access`;
    } else if (keyPending) {
      sub.textContent = `${count} · your key is on its way`;
    } else {
      sub.textContent = row.default_join ? `${count} · everyone starts here` : count;
    }
    info.appendChild(title);
    info.appendChild(sub);
    item.appendChild(info);
    const btn = document.createElement("button");
    btn.className = "pill-btn";
    if (!joined && (locked || keyPending)) {
      // No dead Join buttons: the state is the row's text (never color
      // alone); a lock is information, not an error.
      btn.classList.add("quiet");
      btn.disabled = true;
      btn.textContent = locked ? "Locked" : "Waiting";
      item.appendChild(btn);
      list.appendChild(item);
      continue;
    }
    if (row.joined) {
      // Already yours — the quiet variant keeps Join the sheet's one loud act.
      btn.classList.add("quiet");
      btn.textContent = "Open";
      btn.onclick = () => {
        backdrop.remove();
        openThread(row.id);
      };
    } else {
      btn.textContent = "Join";
      btn.onclick = async () => {
        btn.disabled = true;
        try {
          const r = await fetch(`/api/threads/${encodeURIComponent(row.id)}/join`, {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ token: session.token }),
          });
          if (!r.ok) throw new Error("join failed");
          await loadThreads();
          renderThreadList();
          // Tell the room — the same action-line shape announceJoin sends,
          // but in the joiner's own voice ("Paul joined", not "… added Paul").
          // The join field nudges other clients to refresh their member list.
          const key = threadKeys[row.id];
          if (key && ws && ws.readyState === WebSocket.OPEN) {
            const me = session.name || "New member";
            const payload = { name: me, text: `${me} joined`, join: myUserId ? [myUserId] : [], ts: Date.now(), action: true };
            if (myUserId) payload.uid = myUserId;
            ws.send(JSON.stringify({ type: "msg", thread_id: row.id, blob: await encrypt(key, payload) }));
          }
          // The sheet stays up until we're actually in: a failure above lands
          // in the catch with the retry button still visible (re-running the
          // join is safe — the server treats it as idempotent).
          backdrop.remove();
          openThread(row.id);
        } catch (e) {
          console.error(e);
          btn.disabled = false;
          btn.textContent = "Couldn't join — try again";
        }
      };
    }
    item.appendChild(btn);
    list.appendChild(item);
  }
  if (!list.childElementCount) {
    // Every row failed to decrypt (e.g. open_keys minted against a different
    // instance key) — say so rather than presenting a silently empty sheet.
    const p = document.createElement("p");
    p.className = "sub";
    p.style.padding = "0 4px 6px";
    p.textContent = "Couldn't read the group directory on this device — try again in a moment.";
    card.appendChild(p);
  }
}

// Apps directory (⌘K → "Open apps"): the personal apps as a plain pick list —
// tap one to open (or create on first use) its app-thread. Same rows the
// New-chat sheet shows under "Apps", including the connected-service gate: a
// `requiresService` app only lists once its service is linked, and stays hidden
// until /api/connected answers (no flash of a not-yet-usable app).
function showApps() {
  const backdrop = modal();
  const card = backdrop.querySelector(".sheet");
  const head = document.createElement("div");
  head.className = "sheet-head";
  const h = document.createElement("h2");
  h.textContent = "Apps";
  head.appendChild(h);
  card.appendChild(head);
  const list = document.createElement("div");
  list.className = "pick-list";
  card.appendChild(list);
  let connectedServices = null; // null = unknown yet; a Set once loaded
  const paint = () => {
    list.innerHTML = "";
    for (const app of personalApps()) {
      if (app.requiresService && !(connectedServices && connectedServices.has(app.requiresService)))
        continue;
      const b = document.createElement("button");
      b.className = "list-row";
      const g = document.createElement("span");
      g.className = "avatar app-avatar";
      appGlyphInto(g, app);
      const nm = document.createElement("span");
      nm.textContent = app.title || app.name;
      b.append(g, nm);
      b.onclick = async () => {
        backdrop.remove();
        const id = await resolveAppThread(app.name);
        if (id) openThread(id);
      };
      list.appendChild(b);
    }
  };
  fetch(`/api/connected?token=${encodeURIComponent(session.token)}`)
    .then((r) => (r.ok ? r.json() : { services: [] }))
    .then((j) => {
      connectedServices = new Set(j.services || []);
      paint();
    })
    .catch(() => {});
  paint();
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
  // An open community group also ships its key encrypted under the instance
  // key — or under an access level's key when gated (opts.openTier), so only
  // that level can discover and join. The server can open neither blob.
  // Picked members still get their normal wrapped copy above.
  if (group && opts.open) {
    const src = opts.openTier ? tierKeys[opts.openTier] : instanceKey;
    if (!src) throw new Error("no wrapping key yet");
    body.visibility = "open";
    body.open_key = await encrypt(src, { k: b64 });
    if (opts.openTier) body.open_tier = opts.openTier;
  }
  const r = await (
    await fetch("/api/threads", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body),
    })
  ).json();
  // Surface the server's refusal reason ("dms closed" — the person's DM door,
  // issue #578) so callers can answer with honest copy, not a generic failure.
  if (!r.thread_id) throw new Error(r.error || "no thread id");
  // The server dedupes DMs: if one already exists it returns it with existing:true.
  // Keep that thread's real key — don't overwrite it with the throwaway key we
  // generated for the would-be new thread (which no member could decrypt).
  if (!r.existing) {
    threadKeys[r.thread_id] = key;
    threadKeyB64[r.thread_id] = b64;
  }
  // An open, ungated group can be marked default (new members auto-join) at
  // creation — a separate admin-gated call after the thread exists. Ungated
  // only: the server refuses default on a level-gated group.
  if (opts.default && opts.open && !opts.openTier && !r.existing) {
    await fetch(`/api/threads/${encodeURIComponent(r.thread_id)}/default`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token, default: true }),
    }).catch(() => {});
  }
  return r.thread_id;
}

// ---- inviting a new person straight into a DM ---------------------------

// inviteSomeone creates a pending DM with a brand-new person plus a link they use
// to join. The browser generates the DM key, wraps it to us (so we hold it) and
// encrypts it to the invite secret (so the joiner recovers it) — the server only
// stores blobs. Returns the pending thread id; the link lands in inviteLinks.
// An error whose message is written FOR the member — the sheet's failure
// handler (go, above) shows these inline instead of the generic label.
function friendlyError(message) {
  return Object.assign(new Error(message), { friendly: true });
}

// Why an invite can't mint yet: the invitee's name seals under the shared
// instance key, which hasn't reached this device. When the server reported
// holder liveness (#785), say the honest thing — including the way out when
// the holders look gone for good (the admin console's key reset).
function keylessInviteReason() {
  const h = keyHolderState;
  if (h && !h.online) {
    const since = h.lastActive
      ? ` since ${new Date(h.lastActive * 1000).toLocaleDateString([], { month: "long", year: "numeric" })}`
      : "";
    return (
      `The members who hold this space's shared key haven't been online${since}. ` +
      `Invites need that key. If those members are gone for good, an admin can reset the shared key from the admin console.`
    );
  }
  return "This space's shared key hasn't reached your device yet — it arrives automatically when another member who holds it comes online. Until then, invites can't be created.";
}

async function inviteSomeone(name, tierID = "") {
  const T = randomSecret();
  const { id, wrapKey, claimHash, bindKey } = await deriveInvite(T);
  const { key, b64 } = await generateKey();
  const me = roster.find((e) => e.user_id === myUserId);
  if (!me || !me.public_key) throw friendlyError("Your account is still loading — give it a second and try again.");
  if (!instanceKey) throw friendlyError(keylessInviteReason());
  const selfWrapped = await wrapThreadKey(b64, me.public_key);
  const wrapped = await encrypt(wrapKey, { threadKey: b64 });
  // The invitee's name is stored encrypted under the instance key (the server never
  // sees it); the plaintext name rides in the invite link's #fragment for pre-fill.
  const labelBlob = await encrypt(instanceKey, name);
  const r = await (
    await fetch("/api/invites", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token, label_blob: labelBlob, id, wrapped, self_wrapped: selfWrapped, claim_hash: claimHash, tier_id: tierID }),
    })
  ).json();
  if (!r.thread_id) throw new Error("invite failed");
  threadKeys[r.thread_id] = key;
  threadKeyB64[r.thread_id] = b64;
  inviteLinks[r.thread_id] = inviteLink(name, T);
  // Key transparency (#573): stash the T-derived bind key against the invitee's
  // user id, so once they join and publish a key, verifyInviteBindings() can
  // confirm the roster key is the one THEY published (not a server substitute).
  if (r.user_id) rememberInviteBindKey(r.user_id, bindKey);
  // Add the (keyless) invitee to our local roster now, so the pending DM titles by
  // their name straight away — without waiting for the next connections reload.
  if (r.user_id && !roster.some((e) => e.user_id === r.user_id)) {
    roster.push({ user_id: r.user_id, label: name, label_blob: labelBlob, public_key: "", avatar: "" });
  }
  // The name I invited them under becomes MY name for them (#577): if they pick
  // a different one at signup I keep this, and their rename prompts me once.
  if (r.user_id) {
    nicknames[r.user_id] = { name, seen: name };
    nicknameOps.set(r.user_id, { name, seen: name });
    await saveNicknames(); // a failed save self-retries; never blocks the invite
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
  const name = publishedLabel(other); // rides in the link they open — never my private name for them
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

  // The invitee's identity leads — the same tile the sidebar and header use —
  // so the card reads as "them", not as a system notice.
  const av = avatarEl(invitee.label);
  av.classList.add("avatar-lg", "pending-avatar");
  card.appendChild(av);

  const title = document.createElement("div");
  title.className = "pending-title";
  title.textContent = invitee.label ? `${invitee.label} hasn't joined yet` : "They haven't joined yet";
  card.appendChild(title);

  const link = inviteLinks[t.id];
  const msg = document.createElement("p");
  msg.textContent = link
    ? "Send them this link to let them in. It's the key to this chat — anyone who has it can read it, so share it privately."
    : "This device doesn't hold their invite link. Create a fresh one to send them — it's the key to this chat, so share it privately.";
  card.appendChild(msg);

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
    // Copying the link is THE action here — it gets the primary pill.
    const copyBtn = document.createElement("button");
    copyBtn.textContent = "Copy link";
    copyBtn.onclick = () => copyToButton(link, copyBtn);
    row.appendChild(copyBtn);
  } else {
    const get = document.createElement("button");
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
  // On a sealed instance the fragment also carries the branding key, so the
  // join card can show what the invitee is joining (docs/no-plaintext.md).
  return `${location.origin}/join/join#${buildInviteFragment(T, name, brandingB || "")}`;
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
    link = `${location.origin}/join/join#${buildInviteFragment(T, session.name, brandingB || "")}`;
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
  // A passkey backup is the one-tap alternative to saving the link: enrol (or
  // update) this instance with the home server. Only shown when a home server
  // is configured — launchEnrol is a no-op otherwise.
  if (window.__homeOrigin) {
    const backup = document.createElement("button");
    backup.className = "secondary";
    backup.textContent = "Back up";
    backup.onclick = () => {
      backdrop.remove(); // web navigates same-tab; native/PWA opens a new context
      launchEnrol(session);
    };
    row.appendChild(backup);
  }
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
function paintAvatar(el, name, loader, alt) {
  // Avatars are background-image spans, invisible to screen readers without
  // this: the member's own (encrypted) photo description wins over their name.
  el.setAttribute("role", "img");
  el.setAttribute("aria-label", alt || name || "");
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
  const meAlt = () => {
    const e = roster.find((x) => x.user_id === myUserId);
    return (e && e.avatarAlt) || "";
  };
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
      await uploadAvatar(f, meAlt()); // keep the existing description on a photo swap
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
  input.addEventListener("keydown", (e) => {
    if (e.key === "Enter") {
      e.preventDefault();
      save.click(); // Enter saves, like any single-field form
    }
  });
  card.appendChild(label);
  card.appendChild(input);

  // "About you": free text encrypted under the instance key, shown under your
  // name to the people you chat with. Needs the key to encrypt — until it
  // arrives the field waits, like the photo button (which already nudges).
  const meEntry = () => roster.find((x) => x.user_id === myUserId);
  const aboutLabel = document.createElement("label");
  aboutLabel.className = "field-label";
  aboutLabel.style.marginTop = "14px"; // air between the name field and this one
  aboutLabel.textContent = "About you";
  const about = document.createElement("textarea");
  about.id = "me-about"; // so refreshProfilePhotoBtn() can enable it live
  about.rows = 3;
  about.maxLength = 280;
  about.placeholder = instanceKey ? "A line or two about yourself" : "Syncing keys…";
  about.disabled = !instanceKey;
  const e = meEntry();
  about.value = (e && e.about) || "";
  card.appendChild(aboutLabel);
  card.appendChild(about);

  // DM privacy (issue #578): who may START a direct message with you. Honest
  // about the carve-out — admins and bots still can (the operator must stay
  // reachable; Eleven's welcome DM is how onboarding speaks). Saved on change,
  // independent of the Save button, like a settings switch.
  const dmLabel = document.createElement("label");
  dmLabel.className = "field-label";
  dmLabel.style.marginTop = "14px";
  dmLabel.textContent = "Who can message you directly";
  dmLabel.htmlFor = "me-dm-privacy";
  const dmSel = document.createElement("select");
  dmSel.id = "me-dm-privacy";
  for (const [val, text] of [
    ["everyone", "Everyone in this space"],
    ["nobody", "No one"],
  ]) {
    const o = document.createElement("option");
    o.value = val;
    o.textContent = text;
    dmSel.appendChild(o);
  }
  const dmNote = document.createElement("div");
  dmNote.className = "field-note";
  dmNote.textContent = "Existing chats keep working. Admins and helper bots can always reach you.";
  fetch(`/api/me?token=${encodeURIComponent(session.token)}`)
    .then((r) => r.json())
    .then((m) => {
      dmSel.value = m.dm_privacy === "nobody" ? "nobody" : "everyone";
    })
    .catch(() => {});
  dmSel.onchange = async () => {
    dmSel.disabled = true;
    try {
      const r = await fetch("/api/dm-privacy", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: session.token, dm_privacy: dmSel.value }),
      });
      if (!r.ok) throw new Error("server");
    } catch {
      dmNote.textContent = "Couldn't save — try again.";
    } finally {
      dmSel.disabled = false;
    }
  };
  card.appendChild(dmLabel);
  card.appendChild(dmSel);
  card.appendChild(dmNote);

  // Your access levels — read-only here (an admin, or another member of the
  // level, grants them; docs/community-and-tiers.md). The self-facing mirror
  // of the chips on someone else's profile card; fetched fresh, hidden when
  // you're in none so members of spaces without levels see nothing.
  const levelLabel = document.createElement("label");
  levelLabel.className = "field-label";
  levelLabel.style.marginTop = "14px";
  levelLabel.textContent = "Your access levels";
  levelLabel.style.display = "none";
  const levelChips = document.createElement("div");
  levelChips.className = "level-chips";
  levelChips.style.justifyContent = "flex-start"; // left-aligned under the label
  card.appendChild(levelLabel);
  card.appendChild(levelChips);
  const levelNotes = document.createElement("div");
  card.appendChild(levelNotes);
  loadTiers().then(() => {
    // A membership link when the space sells any level, or you already
    // subscribe — the way in to subscribe/change/cancel.
    if (tiers.some((tt) => tt.price_cents > 0 || tt.status)) {
      const mrow = document.createElement("div");
      mrow.style.cssText = "margin-top:12px";
      const mbtn = document.createElement("button");
      mbtn.className = "linkish";
      mbtn.textContent = "Manage membership";
      mbtn.onclick = () => {
        backdrop.remove();
        showMembership();
      };
      mrow.appendChild(mbtn);
      card.appendChild(mrow);
    }
    const mine = tiers.filter((tt) => (tt.members || []).includes(myUserId));
    if (!mine.length) return;
    levelLabel.style.display = "";
    for (const tt of mine) {
      const chip = document.createElement("span");
      chip.className = "level-chip";
      chip.textContent = tt.name;
      levelChips.appendChild(chip);
    }
    // Per-level visibility in the member's own words:
    //  - "user"  → a live toggle they control.
    //  - "hidden" → a muted note (members-only; no control).
    //  - "shown"  → nothing (the default; a note per level would be clutter).
    for (const tt of mine) {
      if (tt.visibility === "user") {
        const row = document.createElement("label");
        row.style.cssText =
          "display:flex;align-items:center;gap:8px;font-size:13px;color:var(--muted);margin-top:8px;cursor:pointer";
        const cb = document.createElement("input");
        cb.type = "checkbox";
        // Escape the app-wide `input { width:100% }` rule, which would make the
        // checkbox a full-width flex item and shove the label to the far edge.
        cb.style.cssText = "width:18px;height:18px;flex:none;margin:0";
        cb.checked = !tt.hidden; // hidden=true → currently NOT shown to others
        cb.onchange = async () => {
          cb.disabled = true;
          const ok = await setTierShown(tt.id, cb.checked);
          cb.disabled = false;
          if (ok) tt.hidden = !cb.checked;
          else cb.checked = !cb.checked; // revert on failure
        };
        const txt = document.createElement("span");
        txt.textContent = `Show “${tt.name}” on my profile`;
        row.append(cb, txt);
        levelNotes.appendChild(row);
      } else if (tt.visibility === "hidden") {
        const note = document.createElement("p");
        note.className = "sub";
        note.style.margin = "6px 0 0";
        note.textContent = `“${tt.name}” shows only to its members.`;
        levelNotes.appendChild(note);
      }
    }
  });

  // Away: pins your presence dot to away, so activity doesn't flip it back to
  // online. Applies immediately (server-stored, follows you across devices) —
  // Save is only for the name.
  const awayRow = document.createElement("label");
  awayRow.className = "toggle-row away-row";
  const awayCb = document.createElement("input");
  awayCb.type = "checkbox";
  awayCb.className = "switch";
  awayCb.setAttribute("role", "switch");
  awayCb.disabled = true; // until /api/me reports the current value
  const awayText = document.createElement("span");
  awayText.textContent = "Set yourself as away";
  awayRow.appendChild(awayText); // text left, switch right (settings idiom)
  awayRow.appendChild(awayCb);
  const awayNote = document.createElement("p");
  awayNote.className = "away-note";
  fetch(`/api/me?token=${encodeURIComponent(session.token)}`)
    .then((r) => r.json())
    .then((me) => {
      awayCb.checked = !!me.away;
      awayCb.disabled = false;
    })
    .catch(() => {
      awayNote.textContent = "Couldn't load your status.";
    });
  awayCb.onchange = async () => {
    const away = awayCb.checked;
    awayCb.disabled = true;
    awayNote.textContent = "";
    try {
      const r = await fetch("/api/presence", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: session.token, away }),
      });
      if (!r.ok) throw new Error();
      // Our own dot updates via the presence frame the server echoes back.
    } catch {
      awayCb.checked = !away; // didn't stick — say so inline, no toast
      awayNote.textContent = "Couldn't update — try again.";
    } finally {
      awayCb.disabled = false;
    }
  };
  card.appendChild(awayRow);
  card.appendChild(awayNote);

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
      setCurrentUser(myUserId, session.name); // emitted events carry the new name
      const me = document.getElementById("me-avatar");
      if (me) paintAvatar(me, session.name, meAvatar);
      // Publish the (encrypted) label NOW — without this, everyone else keeps
      // seeing "Someone" until this browser's next full reload happens to
      // republish it. The welcome/setup bridge already does the same.
      publishMyLabel();
    }
    const nextAbout = about.value.trim().slice(0, 280);
    const cur = meEntry();
    if (!about.disabled && nextAbout !== ((cur && cur.about) || "")) publishMyDescription(nextAbout);
    backdrop.remove();
  };
  foot.appendChild(cancel);
  foot.appendChild(save);
  card.appendChild(foot);
  input.focus();
}

// Encrypt a profile photo with the instance key, upload it, and point the user's
// avatar at the blob. Downscaled small; readable by every member, never the server.
async function uploadAvatar(file, alt = "") {
  if (!instanceKey) throw new Error("no instance key");
  const { bytes } = await processImage(file, 400);
  if (bytes.length > MAX_UPLOAD) throw new Error("too big");
  const enc = await encryptBytes(instanceKey, bytes);
  const res = await fetch(`/api/upload?token=${encodeURIComponent(session.token)}`, { method: "POST", body: enc });
  if (!res.ok) throw new Error("upload");
  const { id } = await res.json();
  // The alt text is user content: it ships encrypted under the instance key,
  // like the display name — the server stores an opaque blob. Cap the plaintext
  // so the base64 blob stays well under the server's 4096-char limit (else the
  // avatar POST 400s and — before this — failed silently).
  alt = (alt || "").slice(0, 280);
  const altBlob = alt ? await encrypt(instanceKey, alt) : "";
  const av = await fetch("/api/avatar", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ token: session.token, blob_id: id, alt_blob: altBlob }),
  });
  if (!av.ok) throw new Error("avatar save failed"); // don't let the UI show it as kept
  const me = roster.find((e) => e.user_id === myUserId);
  if (me) {
    me.avatar = id; // so avatarFor() picks it up immediately
    me.avatarAlt = alt;
  }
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
    .finally(async () => {
      // The local message store goes with the session (#457): the next person
      // on this browser profile must find nothing readable.
      try {
        await wipeStore();
      } catch {}
      localStorage.removeItem(SESSION_KEY);
      location.reload();
    });
}

// ---- onboarding: paste-to-join + iOS install ----------------------------

// Claim an invite secret: get a device token, set up the user keypair (generate
// for a new person; unwrap the shipped one for an added device), register the
// public key, and store the session.
async function claimInvite(T, name) {
  const { id, wrapKey, claimSecret, bindKey } = await deriveInvite(T);
  const info = await (await fetch(`/api/key-invite/${encodeURIComponent(id)}`)).json();
  if (!info.ok) throw new Error("invite unavailable");
  let pub, priv, wrappedSelf = "", addDevice = false;
  if (info.wrapped) {
    const payload = await decrypt(wrapKey, info.wrapped);
    if (payload.priv) {
      // Add-device link: it carries this user's own keypair.
      pub = payload.pub;
      priv = payload.priv;
      addDevice = true;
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
  // Key transparency (#573): a fresh joiner MACs its public key under the
  // T-derived bind key so the inviter can verify it. Add-device re-registers an
  // existing key (its original binding stands), so no MAC. Computed in its own
  // try — a bind-MAC hiccup must never break the load-bearing pubkey publish +
  // session save below (that would leave a claimed-but-keyless broken join).
  let mac = "";
  try {
    if (!addDevice && bindKey) mac = await bindMac(bindKey, pub);
  } catch {}
  await fetch("/api/pubkey", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ token: claim.token, public_key: pub, bind_mac: mac }),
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
  // A bare browser visit with no session belongs on the home server's sign-in
  // page — members recover their spaces there, new people learn what Eleven
  // is, and the instance's landing reveals nothing (which sealed branding
  // makes literal). The card below survives for the one surface that NEEDS
  // it: the installed Home-Screen app consumes invite links by paste — it has
  // no other way in — and ?stay=1 keeps it reachable everywhere (debugging,
  // and a deliberate "no, this instance's page" bookmark). Native webviews
  // never get here (route() hands embed to bootEmbed first). The origin check
  // also skips a dev page served without __HOME_ORIGIN__ substitution.
  const standalone =
    matchMedia("(display-mode: standalone)").matches || window.navigator.standalone === true;
  const home = window.__homeOrigin || "";
  if (!standalone && home.startsWith("http") && !new URLSearchParams(location.search).has("stay")) {
    return location.replace(home);
  }
  hideLoading();
  app.appendChild(tpl("noinvite-tpl"));
  // Public branding: reveal the server photo once /api/group confirms one is
  // set (the name is already substituted server-side). Same flag join.js uses.
  fetch("/api/group").then((r) => r.json()).then((g) => {
    const img = document.getElementById("join-brand-photo");
    if (!img || !g) return;
    if (g.avatar) {
      img.alt = g.avatar_alt || "";
      img.src = "/api/server-avatar";
      img.classList.remove("hidden");
    } else if (!g.name_set) {
      // No photo AND no admin-chosen name: an unbranded instance. Show the
      // Eleven mark rather than a bare default — never a hand-rolled glyph.
      img.alt = "";
      img.src = "/static/icon-192.png";
      img.classList.remove("hidden");
    }
  }).catch(() => {});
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

  // The one CTA: Sign in (passkey restore via home). The paste form stays
  // folded behind "Have an invite link?" — still essential for the iOS
  // Home-Screen app, which can only consume an invite link by pasting it here.
  const showJoinForm = () => {
    document.getElementById("join-intro").classList.remove("hidden");
    document.getElementById("paste-join").classList.remove("hidden");
    document.getElementById("invite-reveal-row").classList.add("hidden");
    linkInput.focus();
  };
  document.getElementById("invite-reveal").onclick = showJoinForm;
  const restoreRow = document.getElementById("restore-row");
  if (restoreRow && canRestore()) {
    restoreRow.style.display = "";
    document.getElementById("restore-btn").onclick = () => { launchRestore(); };
  } else {
    // No home server configured (or the native wrapper, where the ceremony
    // can't run): the join form is the only door — show it up front.
    showJoinForm();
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
    // name may be EMPTY (not just missing): a setup-invite claim signs in
    // nameless and the setup conversation asks for the name in-chat.
    if (s && s.token && typeof s.name === "string" && s.userPub && s.userPriv) return s;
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
    // Contextual: inside an app-thread its local commands lead and its global
    // aliases drop out (commandCatalog handles both when given the thread).
    return commandCatalog(activeId)
      .filter((c) => (!c.bot || hasBot) && c.name.slice(1).toLowerCase().startsWith(q))
      .slice(0, 8)
      .map((c) => ({ command: c.name, desc: c.desc, args: c.args, insert: c.name + " " }));
  }
  if (tok.kind === "emoji") {
    return emojiMatches(tok.query, 8).map((m) => ({ glyph: m.emoji, code: m.code, insert: m.emoji }));
  }
  const q = tok.query.toLowerCase();
  // Apps added to THIS chat are mentionable too — "@To-do buy milk" runs the
  // app's default command in place (see runAppMention). They rank after people.
  const appMatches = (activeId && !threadApp[activeId] ? groupAppsFor(activeId) : [])
    .filter((a) => a.defaultCommand && (a.title || a.name).toLowerCase().includes(q))
    .map((a) => ({ name: a.title || a.name, glyph: a.glyph || "▦", insert: "@" + (a.title || a.name) + " " }));
  return [
    ...roster
      // rosterMatches: typing the name YOU call someone finds them too — but
      // what inserts is always the published @name every member can resolve.
      .filter((e) => e.user_id !== myUserId && e.label && rosterMatches(e, q))
      .map((e) => {
        // Rows show the name I use for them (#577); the insert stays the
        // published @name every member can resolve — goesBy says so when
        // the two differ.
        const shown = displayNameFor(nicknames[e.user_id], e.label);
        return { name: shown, goesBy: shown === e.label ? "" : e.label, userId: e.user_id, insert: "@" + e.label + " " };
      }),
    ...appMatches,
  ].slice(0, 8);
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
      // I call them something else — say whose @name will insert.
      if (it.goesBy) {
        const d = document.createElement("span");
        d.className = "ta-desc";
        d.textContent = "@" + it.goesBy;
        row.appendChild(d);
      }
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

// Small menu anchored to a tapped @mention. One action for now — message the
// person (reopen the existing DM, or start one) — with room to grow.
function openMentionMenu(entry, anchor) {
  document.querySelector(".mention-menu")?.remove();
  const pop = document.createElement("div");
  pop.className = "mention-menu";
  const msg = document.createElement("button");
  msg.className = "mention-menu-item";
  msg.textContent = `Message ${entry.label}`;
  msg.onclick = () => {
    pop.remove();
    openOrCreateDM(entry.user_id);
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
