// The Admin app — the in-app replacement for the /admin console page
// (docs/conversational-onboarding.md §2). Admin-only: it's system-scope (never
// offered in the Apps menu). The ways in (`/admin`, the setup conversation's
// "Open admin" chip, the palette, New chat) are gated on the caller's role and
// open Admin's page, adminway.js. This thread is its chat: what's new in Eleven,
// and a line for each new report and request to join, with a button that goes to
// it. In the apps up to 0.9.18 it's also where the settings panel is.
//
// Like the setup conversation (and unlike ordinary mini-apps), this is a
// HOST-OWNED surface: instance settings are real server state, not thread
// events, so everything reads and writes through the host bridge
// (setSetupBridge in shell.js) — the app itself holds no tokens and no fetch
// calls of its own. What lives in the thread's event log is the updates: the
// notes adminnotes.js posts, and the lines adminway.js does.
//
// 🤖 This module is the registration only (events, /admin, chatMessage), so
// it stays cheap to load at boot; the panel itself lives in adminpanel.js and is
// fetched the first time an app shows it.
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

// A line with a button that goes to that part of Admin.
const line = (text, topic, label) => ({ text, actions: [{ type: "open_admin", topic, label }] });

export const app = defineApp({
  name: "admin",
  title: "Admin",
  glyph: "🛠️",
  symbol: "wrench.adjustable", // native chrome: the SF Symbols name iOS/Mac render (docs/icons.md)
  logo: ICON_WRENCH,
  places: [], // host-mounted (the admin thread) — never user-instantiable
  snapshot: false,
  // 🤖 On the web it's only a chat. The apps up to 0.9.18 load this page to draw
  // the settings panel, and read here that it has two views and which is first.
  chatOnly: typeof window !== "undefined" && !window.__lchatEmbed,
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
    // record — adminway.js posts one per server-throttled burst; no state folds.
    "admin.report": (s) => s,
    // 🤖 The same for somebody asking to join.
    "admin.ask": (s) => s,
  },

  // The Admin thread's dot lights for these lines even though your own
  // client wrote them (the shell's live path skips own messages; the
  // load-time path consults this hook, so the dot survives a reload too).
  unread: (e) => e.type === "admin.report" || e.type === "admin.ask",

  // A posted note reads as a message from Admin; the baseline is silent
  // housekeeping. This hook is also the companion-view opt-in (see apps.js).
  chatMessage(e) {
    // once: two of an admin's browsers may both have posted it.
    if (e.type === "admin.note" && e.text) return { text: e.text, once: true };
    const n = Number(e.n) || 1, many = n.toLocaleString();
    if (e.type === "admin.report") {
      return n > 1
        ? line(`${many} reports are waiting.`, "reports", "See the reports")
        : line("A new report is waiting.", "reports", "See the report");
    }
    if (e.type === "admin.ask") {
      return line(n > 1 ? `${many} people are asking to join.` : "Someone is asking to join.", "invites", "See who");
    }
    return null;
  },

  chatIntro: "What’s new in Eleven is posted here, along with new reports and requests to join.",

  // The panel, for the apps up to 0.9.18.
  render: lazyRender("admin", () => import("../adminpanel.js")),
});
