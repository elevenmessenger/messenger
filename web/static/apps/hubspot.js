// The HubSpot companion app (docs/integrations.md § companion apps). Once
// you've connected HubSpot in Integrations (OAuth or a private-app token),
// this app installs: recent contacts and deals as a small dashboard in its
// own thread.
//
// Same rail as the GitHub and Stripe apps: NO HubSpot sidecar. Every fetch
// goes through ctx.host.connected.requestOp (a one-shot read grant sealed to
// the instance's existing bot); results are bounded by the hubspot manifest's
// `pick` projections, fold into state as typed events, and sync across
// devices via snapshots. TAKEOVER app (no chatMessage): CRM data never echoes
// into chat bubbles or notifications.
//
// 🤖 The surface (render + styles) lives in hubspotui.js, fetched the first
// time the app opens (lazyRender in appmount.js), so it stays off the boot path.
import { defineApp, lazyRender } from "../apps.js";
import { LOGO_HUBSPOT } from "../logos.js";

// Results arrive pick-projected with flattened dot-path keys
// ("properties.email") — normalise once at fold time, drop the malformed.
const normContacts = (list) =>
  (Array.isArray(list) ? list : [])
    .filter((c) => c && typeof c.id === "string")
    .map((c) => ({
      id: c.id,
      email: typeof c["properties.email"] === "string" ? c["properties.email"] : "",
      first: typeof c["properties.firstname"] === "string" ? c["properties.firstname"] : "",
      last: typeof c["properties.lastname"] === "string" ? c["properties.lastname"] : "",
      created: typeof c.createdAt === "string" ? c.createdAt : "",
    }));

const normDeals = (list) =>
  (Array.isArray(list) ? list : [])
    .filter((d) => d && typeof d.id === "string")
    .map((d) => ({
      id: d.id,
      name: typeof d["properties.dealname"] === "string" ? d["properties.dealname"] : "",
      amount: typeof d["properties.amount"] === "string" ? d["properties.amount"] : "",
      stage: typeof d["properties.dealstage"] === "string" ? d["properties.dealstage"] : "",
      close: typeof d["properties.closedate"] === "string" ? d["properties.closedate"] : "",
      created: typeof d.createdAt === "string" ? d.createdAt : "",
    }));

export const app = defineApp({
  name: "hubspot",
  title: "HubSpot",
  blurb: "Contacts & deals",
  glyph: "🧲",
  mark: "hubspot", // native chrome: the vendored template asset iOS/Mac render (docs/icons.md)
  logo: LOGO_HUBSPOT,
  places: ["you"],
  // Only listed in New chat once HubSpot is linked (shell.js gates on this).
  requiresService: "hubspot",
  initialState: () => ({ contacts: [], deals: [], fetchedAt: 0 }),

  events: {
    "hubspot.contacts": (s, e) => (Array.isArray(e.contacts) ? { ...s, contacts: normContacts(e.contacts), fetchedAt: e.ts || s.fetchedAt } : s),
    "hubspot.deals": (s, e) => (Array.isArray(e.deals) ? { ...s, deals: normDeals(e.deals), fetchedAt: e.ts || s.fetchedAt } : s),
  },

  render: lazyRender("hubspot", () => import("../hubspotui.js")),
});
