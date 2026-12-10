// 🤖 The words for Eleven's closing plans beat — pure, DOM-free, so the
// setup conversation's price lines are Node-tested (test/planbook.test.mjs).
// The Swift twin is LChatCore/PlanBook.swift; the two pin the same cases.
//
// Input is home's public price book (GET <home>/api/pricebook):
//   { tiers: [{ key, name, label, eur?, per_seat?, min_seats?, business?,
//               storage_bytes?, storage_bytes_per_seat? }],
//     free_storage_bytes? }
// Prices and allowances are CONFIG (docs/tier-economics.md), never code: every
// figure here comes out of the book. Numbers are formatted for the reader's
// locale (Intl), and counts pluralise. Every tier is annual-only today
// (docs/tier-economics.md § The price book), so a numeric sticker reads
// "a year"; a tier without a numeric `eur` falls back to its operator-
// written `label` verbatim.

// formatStorage: decimal units, matching how storage is priced and enforced
// (parseByteSize in internal/cloud/meter.go — 1 GB = 1e9 bytes). "" for nothing to say.
export function formatStorage(bytes, locale) {
  const b = Number(bytes) || 0;
  if (b <= 0) return "";
  const [unit, div] = b >= 1e12 ? ["TB", 1e12] : b >= 1e9 ? ["GB", 1e9] : ["MB", 1e6];
  const n = new Intl.NumberFormat(locale, { maximumFractionDigits: 1 }).format(b / div);
  return n + " " + unit;
}

// formatEuros: a sticker in the reader's locale — cents only when there are
// cents (€5.50, €11, €0.11), so whole prices don't sprout ".00".
export function formatEuros(eur, locale) {
  const whole = Math.round(eur * 100) % 100 === 0;
  return new Intl.NumberFormat(locale, {
    style: "currency",
    currency: "EUR",
    minimumFractionDigits: whole ? 0 : 2,
    maximumFractionDigits: whole ? 0 : 2,
  }).format(eur);
}

// planPriceText: one tier's price, said plainly.
//   flat:      "€5.50 a year"
//   per seat:  "€11 per person a year" (business) / "€0.11 per member a year"
//   floored:   + " (€11 minimum, covering the first 100 members)"
//   business:  + ", excl. VAT" (its prices are quoted ex-VAT — pricing-bands.md)
export function planPriceText(tier, locale) {
  const eur = Number(tier && tier.eur) || 0;
  if (eur <= 0) return (tier && tier.label) || "";
  let out = formatEuros(eur, locale);
  if (tier.per_seat) {
    out += tier.business ? " per person a year" : " per member a year";
    const min = Number(tier.min_seats) || 0;
    if (min > 1) {
      const count = min.toLocaleString(locale);
      out += " (" + formatEuros(eur * min, locale) + " minimum, covering the first " + count + " members)";
    }
  } else {
    out += " a year";
  }
  if (tier.business) out += ", excl. VAT";
  return out;
}

// planStorageText: what a tier holds — "5 GB of storage", or per person on a
// per-seat tier ("11 GB of storage per person"). "" when caps are unconfigured.
export function planStorageText(tier, locale) {
  if (!tier) return "";
  const per = formatStorage(tier.storage_bytes_per_seat, locale);
  if (per) return per + " of storage per " + (tier.business ? "person" : "member");
  const flat = formatStorage(tier.storage_bytes, locale);
  return flat ? flat + " of storage" : "";
}

// planLine: one bullet of the beat's list — "• Family: €5.50 a year · 5 GB of
// storage". null for a tier the book can't describe (no name, no price).
export function planLine(tier, locale) {
  const price = planPriceText(tier, locale);
  if (!tier || !tier.name || !price) return null;
  const storage = planStorageText(tier, locale);
  return "• " + tier.name + ": " + price + (storage ? " · " + storage : "");
}

// planBeat: everything the flow's bridge needs, from one price-book body.
//   { list: "• …\n• …" ("" = no paid plans to talk through),
//     freeStorage: "1 GB" ("" = the free allowance isn't published) }
export function planBeat(body, locale) {
  const tiers = (body && Array.isArray(body.tiers) ? body.tiers : []);
  const lines = tiers.map((t) => planLine(t, locale)).filter(Boolean);
  return { list: lines.join("\n"), freeStorage: formatStorage(body && body.free_storage_bytes, locale) };
}

// plansPageURL: the home page's plans picker for THIS space — the upgrade
// deep link home already honours (#upgrade=<host>; it waits through sign-in
// and opens for the space's creator).
export function plansPageURL(homeOrigin, host) {
  if (!homeOrigin || !host) return "";
  return homeOrigin.replace(/\/+$/, "") + "/#upgrade=" + encodeURIComponent(host);
}
