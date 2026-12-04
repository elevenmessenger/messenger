// Integrations — the `connect` app (prototype) — docs/connected-services.md.
//
// A registry-driven catalog for linking third-party accounts so a bot can act
// for you. Each service comes from the integrations registry (one reviewed
// manifest per service, served at /api/integrations) and offers two ways in:
// authorize on the provider's own site (OAuth PKCE — no key pasted, no client
// secret exists), or paste a scoped token. Either way the credential is sealed
// in your browser and the server only ever holds an opaque, client-encrypted
// blob. The privileged crypto lives in shell.js and is reached via
// ctx.host.connected (an app can't touch the session keypair, roster, or fetch).
//
// Command: `/connect` opens this surface. (Listing domains is not a generic
// verb owned here — it belongs to the service you connected: the DNSimple app
// owns a context-local `/list` that only works inside its own thread.)
//
// 🤖 The surface (render + styles) lives in connectui.js, fetched the first
// time the app opens (lazyRender in appmount.js), so it stays off the boot path.
import { defineApp, lazyRender } from "../apps.js";
import { LOGO_PLUG } from "../logos.js";

const unavailable = (ctx) => ctx.reply({ text: "Connecting services isn't available here yet." });

export const app = defineApp({
  name: "connect",
  title: "Integrations",
  // A one-line blurb shown as the sidebar subtitle before the thread has any
  // activity (mirrored natively in ThreadStore.appDescriptions — keep in sync).
  blurb: "Connect third-party services",
  glyph: "🔌",
  mark: "plug", // native chrome: the vendored template asset iOS/Mac render (docs/icons.md)
  logo: LOGO_PLUG,
  places: ["you"],
  placeNote: "Connections use your own account credentials — each person links their own.",
  initialState: () => ({}),
  events: {},
  commands: {
    "/connect": {
      desc: "Connect a third-party service",
      args: "",
      run: (_args, ctx) => {
        if (!ctx.host || !ctx.host.connected) return unavailable(ctx);
        ctx.reply({ text: "Open Integrations to link an account — you'll authorize on the provider's site, no key to paste.", actions: [{ label: "Open Integrations", run: ctx.open }] });
      },
    },
  },

  render: lazyRender("connect", () => import("../connectui.js")),
});
