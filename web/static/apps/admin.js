// The Admin app — the in-app replacement for the /admin console page
// (docs/conversational-onboarding.md §2). Admin-only: it's system-scope (never
// offered in the Apps menu). The ways in (`/admin`, the setup conversation's
// "Open admin" chip, the palette, New chat) are gated on the caller's role and
// open Admin's page, adminway.js. This thread is its chat, and what the iPhone
// and Mac apps show.
//
// Like the setup conversation (and unlike ordinary mini-apps), this is a
// HOST-OWNED surface: instance settings are real server state, not thread
// events, so everything reads and writes through the host bridge
// (setSetupBridge in shell.js) — the app itself holds no tokens and no fetch
// calls of its own. The one thing that DOES live in the thread's event log is
// the update stream: release notes the app posts (admin.note), read in the
// companion Chat view — see adminnotes.js.
//
// 🤖 This module is the registration only (events, /admin, chatMessage), so
// it stays cheap to load at boot; the settings panel itself lives in
// adminpanel.js and is fetched the first time an admin opens it.
import { defineApp, setupBridge, registerFloorCommand, lazyRender } from "../apps.js";
import { ICON_WRENCH } from "../icons.js";

// /admin works from any chat (like /tutorial): gated on the caller's role, it
// answers in place for non-admins and opens the panel for admins.
registerFloorCommand("/admin", {
  desc: "Open the admin panel (admins only)",
  run: async (_args, _threadId, reply) => {
    const bridge = setupBridge();
    if (!bridge || !(await bridge.isAdmin())) {
      reply({ text: "Only this space's admins can open the admin panel." });
      return;
    }
    bridge.openAdmin();
  },
});

export const app = defineApp({
  name: "admin",
  title: "Admin",
  glyph: "🛠️",
  symbol: "wrench.adjustable", // native chrome: the SF Symbols name iOS/Mac render (docs/icons.md)
  logo: ICON_WRENCH,
  places: [], // host-mounted (the admin thread) — never user-instantiable
  snapshot: false,
  // A companion app that leads with its Interface: opening Admin shows the
  // settings panel (not the split), with the read-only update stream one
  // Chat-toggle away.
  defaultView: "interface",
  chatReadOnly: true,
  initialState: () => ({ seen: [], skipped: [] }),
  events: {
    // One event per release note posted into this thread; `seen` (the posted
    // ids) is the cross-device watermark deciding what's still new.
    "admin.note": (s, e) => {
      if (typeof e.id !== "string" || !e.id) return s;
      const seen = s.seen || [], skipped = s.skipped || [];
      if (seen.includes(e.id) && !skipped.includes(e.id)) return s;
      return { seen: seen.includes(e.id) ? seen : [...seen, e.id], skipped: skipped.filter((x) => x !== e.id) };
    },
    // First-run baseline: mark everything current as seen, posting nothing.
    // `skipped` remembers which, in case one is tapped in a notification.
    "admin.baseline": (s, e) => {
      if (!Array.isArray(e.ids)) return s;
      const seen = s.seen || [], fresh = [...new Set(e.ids.filter((x) => typeof x === "string" && x && !seen.includes(x)))];
      return { seen: [...seen, ...fresh], skipped: [...(s.skipped || []), ...fresh] };
    },
    // A report-arrival line (issue #578): the bubble in the Chat view IS the
    // record — shell.js posts one per server-throttled burst; no state folds.
    "admin.report": (s) => s,
  },

  // The Admin thread's dot lights for report lines even though your own
  // client wrote them (the shell's live path skips own messages; the
  // load-time path consults this hook, so the dot survives a reload too).
  unread: (e) => e.type === "admin.report",

  // A posted note reads as a message from Admin; the baseline is silent
  // housekeeping. This hook is also the companion-view opt-in (see apps.js).
  chatMessage(e) {
    if (e.type === "admin.note" && e.text) return e.text;
    if (e.type === "admin.report") {
      const n = Number(e.n) || 1;
      return n > 1
        ? `⚠️ A report came in — ${n} are waiting in Reports.`
        : "⚠️ A report came in — it's waiting in Reports.";
    }
    return null;
  },

  // The empty-state intro shown at the top of the Chat view.
  chatIntro: "Updates about this space are posted here — you'll see the release notes whenever your space updates itself.",

  // Full-pane takeover, drawn by adminpanel.js (fetched on first open).
  render: lazyRender("admin", () => import("../adminpanel.js")),
});
