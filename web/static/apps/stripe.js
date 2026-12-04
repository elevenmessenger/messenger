// The Stripe companion app (docs/integrations.md § companion apps). Once
// you've connected Stripe in Integrations (OAuth or a restricted key), this
// app installs: a small dashboard — balance, recent charges, payouts, and
// subscriptions — as its own thread.
//
// Same rail as the GitHub app: NO Stripe sidecar. Every fetch goes through
// ctx.host.connected.requestOp, which seals your credential to the instance's
// existing bot for one read-scoped op; what comes back is bounded by the
// stripe manifest's `pick` projections, folds into state as typed events, and
// syncs across your devices via snapshots. The server relays ciphertext
// throughout. It's a TAKEOVER app (no chatMessage): the dashboard IS the
// thread, so money data never echoes into chat bubbles or notifications.
//
// 🤖 The surface (render + styles) lives in stripeui.js, fetched the first
// time the app opens (lazyRender in appmount.js), so it stays off the boot path.
import { defineApp, lazyRender } from "../apps.js";
import { LOGO_STRIPE } from "../logos.js";

// Stripe amounts are integer minor units except in zero-decimal currencies.
const ZERO_DECIMAL = new Set(["bif", "clp", "djf", "gnf", "jpy", "kmf", "krw", "mga", "pyg", "rwf", "ugx", "vnd", "vuv", "xaf", "xof", "xpf"]);
export function fmtMoney(amount, currency) {
  if (typeof amount !== "number" || !currency) return "—";
  const cur = String(currency).toLowerCase();
  const value = ZERO_DECIMAL.has(cur) ? amount : amount / 100;
  try {
    return new Intl.NumberFormat(undefined, { style: "currency", currency: cur.toUpperCase() }).format(value);
  } catch {
    return `${value} ${cur.toUpperCase()}`;
  }
}

// Results arrive pick-projected (flattened dot-path keys where nested) —
// normalise once at fold time, drop anything malformed.
const normMoneyRows = (list) =>
  (Array.isArray(list) ? list : [])
    .filter((r) => r && typeof r.amount === "number" && typeof r.currency === "string")
    .map((r) => ({
      id: typeof r.id === "string" ? r.id : "",
      amount: r.amount,
      currency: r.currency,
      status: typeof r.status === "string" ? r.status : "",
      refunded: !!r.refunded,
      description: typeof r.description === "string" ? r.description : "",
      created: typeof r.created === "number" ? r.created : 0,
      arrival_date: typeof r.arrival_date === "number" ? r.arrival_date : 0,
    }));

const normBalance = (b) => {
  const part = (list) =>
    (Array.isArray(list) ? list : [])
      .filter((e) => e && typeof e.amount === "number" && typeof e.currency === "string")
      .map((e) => ({ amount: e.amount, currency: e.currency }));
  return b && typeof b === "object" ? { available: part(b.available), pending: part(b.pending) } : { available: [], pending: [] };
};

const normSubs = (list) =>
  (Array.isArray(list) ? list : [])
    .filter((s) => s && typeof s.id === "string")
    .map((s) => ({
      id: s.id,
      status: typeof s.status === "string" ? s.status : "",
      customer: typeof s.customer === "string" ? s.customer : "",
      ending: !!s.cancel_at_period_end,
      period_end: typeof s.current_period_end === "number" ? s.current_period_end : 0,
    }));

export const app = defineApp({
  name: "stripe",
  title: "Stripe",
  blurb: "Balance, charges & payouts",
  glyph: "💳",
  mark: "stripe", // native chrome: the vendored template asset iOS/Mac render (docs/icons.md)
  logo: LOGO_STRIPE,
  places: ["you"],
  // Only listed in New chat once Stripe is linked (shell.js gates on this).
  requiresService: "stripe",
  initialState: () => ({ balance: null, charges: [], payouts: [], subs: [], fetchedAt: 0 }),

  events: {
    "stripe.balance": (s, e) => ({ ...s, balance: normBalance(e.balance), fetchedAt: e.ts || s.fetchedAt }),
    "stripe.charges": (s, e) => (Array.isArray(e.charges) ? { ...s, charges: normMoneyRows(e.charges), fetchedAt: e.ts || s.fetchedAt } : s),
    "stripe.payouts": (s, e) => (Array.isArray(e.payouts) ? { ...s, payouts: normMoneyRows(e.payouts), fetchedAt: e.ts || s.fetchedAt } : s),
    "stripe.subs": (s, e) => (Array.isArray(e.subs) ? { ...s, subs: normSubs(e.subs), fetchedAt: e.ts || s.fetchedAt } : s),
  },

  render: lazyRender("stripe", () => import("../stripeui.js")),
});
