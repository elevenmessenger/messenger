// The DNSimple companion app (docs/connected-services.md § companion apps). Once
// you've linked DNSimple (via the Integrations surface), this app "installs":
// it appears in New chat and opens as its own thread, where the Interface view
// lists your domains and the Chat view reads back as a conversation with it.
//
// There is NO extra sidecar and no new bot: the app fetches your domains through
// the host bridge (ctx.host.connected.requestData), which asks the instance's
// EXISTING bot to run the DNSimple call under a one-op, sealed grant and hand the
// result straight back. The browser can't call DNSimple itself (no CORS), and the
// server only ever relays ciphertext — the token never leaves your trust domain
// except sealed to the bot for that single call.
//
// It's a COMPANION app: implementing chatMessage(e) opts into the Chat | Interface
// split (see apps/README.md). Your domain list is folded state, so it persists
// across devices and survives reopen via the snapshot, just like any other app.
//
// 🤖 The surface (render + styles) lives in dnsimpleui.js, fetched the first
// time the app opens (lazyRender in appmount.js), so it stays off the boot path.
import { defineApp, namespace, lazyRender } from "../apps.js";
import { LOGO_DNSIMPLE } from "../logos.js";

// One declaration of the app's event-type prefix, reused everywhere: N.ev("domains")
// → the "dnsimple.domains" wire type. NOTE: the CSS classes intentionally use a
// shorter `dns-` prefix (not matching the "dnsimple" name), so they're left as
// literals — a single namespace can't produce both "dnsimple." and "dns-".
export const N = namespace("dnsimple");

// Domains arrive as { name, expires_on, auto_renew, state } objects; tolerate the
// older string form (and anything malformed) by normalising to an object with a
// name, dropping the rest.
export const normalizeDomains = (list) =>
  (Array.isArray(list) ? list : [])
    .map((d) => (typeof d === "string" ? { name: d } : d))
    .filter((d) => d && typeof d.name === "string");

export const app = defineApp({
  name: "dnsimple",
  title: "DNSimple",
  glyph: "🌐",
  mark: "dnsimple", // native chrome: the vendored template asset iOS/Mac render (docs/icons.md)
  logo: LOGO_DNSIMPLE,
  places: ["you"],
  // Only listed in New chat once DNSimple is linked (shell.js gates on this).
  requiresService: "dnsimple",
  initialState: () => ({ domains: [], fetchedAt: 0 }),

  // One event: a fetched domain list. The latest refresh wins (replace, not
  // append). Validate defensively — a malformed event folds to a no-op.
  events: {
    [N.ev("domains")]: (s, e) =>
      Array.isArray(e.domains) ? { domains: normalizeDomains(e.domains), fetchedAt: e.ts || s.fetchedAt } : s,
  },

  // Takeover app (NO chatMessage): the domain table IS the whole thread — no Chat
  // view, so a fetch never echoes the list into a chat bubble. (Conversational AI
  // would re-introduce a Chat view later, once there's a bot to actually talk to.)
  // No commands either: the Interface auto-loads + Refreshes; a /list verb would be
  // redundant, and routing it through the bot only risks the bot speaking.

  render: lazyRender("dnsimple", () => import("../dnsimpleui.js")),
});
