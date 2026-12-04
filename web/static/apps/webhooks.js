// The Webhooks app — admin management surface for incoming webhooks (#610,
// docs/webhooks.md). Admin-only and host-owned like the Admin app: webhooks
// are real server state, not thread events, so everything reads and writes
// through the host bridge (setSetupBridge in shell.js) — the app itself holds
// no tokens, no keys, and no fetch calls of its own.
//
// What a webhook IS: an agent identity that turns inbound HTTP on
// https://in.<host>/h/<secret> into encrypted `webhooks.<ns>` events posted
// into ONE thread. This app creates them (name + event namespace + target
// thread), lists them with their URLs and deploy state, and removes them.
//
// Deliberately, this app claims NO wire event types: `webhooks.<ns>` events
// belong to the CONSUMER apps that render them (a CI dashboard claiming
// "webhooks.github", say). Until such an app claims a type, its events are
// silently ignored — the platform contract for unclaimed types
// (test/event-vectors/webhooks.json).
//
// 🤖 The surface (render + styles) lives in webhooksui.js, fetched the first
// time the app opens (lazyRender in appmount.js), so it stays off the boot path.
import { defineApp, setupBridge, registerFloorCommand, openAppThread, lazyRender } from "../apps.js";

// /webhooks works from any chat, gated on role exactly like /admin.
registerFloorCommand("/webhooks", {
  desc: "Manage incoming webhooks (admins only)",
  run: async (_args, _threadId, reply) => {
    const bridge = setupBridge();
    if (!bridge || !(await bridge.isAdmin())) {
      reply({ text: "Only this space's admins can manage webhooks." });
      return;
    }
    openAppThread("webhooks");
  },
});

export const app = defineApp({
  name: "webhooks",
  title: "Webhooks",
  glyph: "📥",
  places: [], // host-mounted, admin-only — never in the Apps picker for members
  snapshot: false,
  initialState: () => ({}),
  events: {}, // no wire types — see the header comment
  render: lazyRender("webhooks", () => import("../webhooksui.js")),
});
