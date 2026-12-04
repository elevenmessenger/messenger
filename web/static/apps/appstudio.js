// App Studio — the member-facing manager for member apps (docs/member-apps.md).
//
// Two ways an app reaches this instance: ask a bot to build one, or write the
// code yourself and deploy it here. This surface lists the apps you've made,
// and lets you paste a single-file app module, Check it (evaluated in the
// sandbox to read back its manifest), and Deploy it — the SAME encryption +
// opaque-origin sandbox every member app runs in, so your code never touches
// keys, the page DOM, or the network.
//
// It's a TRUSTED compiled-in app (it holds the token + instance key to
// encrypt/deploy), so the privileged work lives in ../sandbox.js; App Studio
// is just the UI over it. The authoring rules are at GET /api/member-app-guide.
//
// 🤖 The surface (render + styles) lives in appstudioui.js, fetched the
// first time the app opens (lazyRender in appmount.js), so it stays off the
// boot path.
import { defineApp, lazyRender } from "../apps.js";
import { ICON_PUZZLE } from "../icons.js";

export const app = defineApp({
  name: "appstudio",
  title: "App Studio",
  blurb: "Make and manage your own apps",
  glyph: "🧩",
  logo: ICON_PUZZLE,
  places: ["you"],
  placeNote: "App Studio manages the apps YOU deploy — the apps it builds are what get shared.",
  initialState: () => ({}),
  events: {},
  snapshot: false, // a live view of the server, not an event-sourced app

  render: lazyRender("appstudio", () => import("../appstudioui.js")),
});
