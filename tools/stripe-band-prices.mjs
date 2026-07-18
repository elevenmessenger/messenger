#!/usr/bin/env node
// 🤖 Mint the pricing-band Stripe Prices (docs/pricing-bands.md § Stripe
// implementation) and emit the new LCHAT_STRIPE_PRICES book.
//
// The band table below IS the committed, reviewable artifact — the doc's
// charm-rounded matrix, in cents. The operator runs this from their own
// terminal (the secret key never transits a session or the repo):
//
//   STRIPE_SECRET_KEY=sk_test_… node tools/stripe-band-prices.mjs --book current.json
//   STRIPE_SECRET_KEY=sk_test_… node tools/stripe-band-prices.mjs --book current.json --apply
//
// where current.json holds today's LCHAT_STRIPE_PRICES value. Dry-run by
// default: it prints every action it WOULD take. With --apply it:
//
//   1. verifies each tier's base Price (currency, amount — a mismatch aborts:
//      wrong account or wrong key, nothing is minted),
//   2. sets tax_behavior on base Prices still "unspecified" (consumer tiers
//      inclusive, business exclusive — Stripe allows exactly one such set),
//   3. creates each missing band Price on the SAME product and interval,
//      under lookup_key eleven-<tier>-<band> — the idempotency handle: a
//      re-run finds them and creates nothing,
//   4. prints the complete new price-book JSON, ready for the vault flow
//      (labels + eur + net_eur_year per band, business flags set).
//
// Test first with a sandbox key; the live run is the same command with the
// live key. Nothing here deletes or mutates amounts — existing Prices are
// immutable in Stripe and this tool leans on that.

// ---- the table (docs/pricing-bands.md § The bands, in cents) -----------------

export const BAND_TABLE = {
  family: { base: 500, interval: "year", business: false, bands: { supporter: 700, reduced: 250, solidarity: 125 } },
  friends: { base: 400, interval: "month", business: false, bands: { supporter: 550, reduced: 200 } }, // solidarity is annual-only
  "friends-year": { base: 4000, interval: "year", business: false, bands: { supporter: 5600, reduced: 2000, solidarity: 1000 } },
  business: { base: 9900, interval: "month", business: true, bands: { supporter: 13900, reduced: 4900, solidarity: 2500 } },
  "business-year": { base: 99900, interval: "year", business: true, bands: { supporter: 139900, reduced: 49900, solidarity: 24900 } },
};

// priceLabel renders a cents amount as the book's display label: "€5/year",
// "€5.50/month", "€1,399/year" — whole euros bare, cents as a pair.
export function priceLabel(cents, interval) {
  const euros = cents / 100;
  const whole = Number.isInteger(euros);
  const amount = euros.toLocaleString("en-IE", {
    minimumFractionDigits: whole ? 0 : 2,
    maximumFractionDigits: whole ? 0 : 2,
  });
  return "€" + amount + "/" + interval;
}

// netEURYear estimates what one subscription nets per year after Stripe fees —
// the free pool's revenue input. The model is the standard EEA card rate
// (1.5% + €0.25 per charge); monthly tiers pay the fixed fee twelve times.
// An estimate, stated as such: docs/free-pool.md tolerates the imprecision.
export function netEURYear(cents, interval) {
  const charges = interval === "month" ? 12 : 1;
  const grossYear = (cents / 100) * charges;
  return Math.round((grossYear - grossYear * 0.015 - 0.25 * charges) * 100) / 100;
}

// ---- Stripe plumbing ---------------------------------------------------------

const API = process.env.STRIPE_API_BASE || "https://api.stripe.com";

async function stripe(key, method, path, form) {
  const res = await fetch(API + path, {
    method,
    headers: {
      Authorization: "Bearer " + key,
      ...(form ? { "Content-Type": "application/x-www-form-urlencoded" } : {}),
    },
    body: form ? new URLSearchParams(form).toString() : undefined,
  });
  const body = await res.json().catch(() => ({}));
  if (!res.ok) {
    throw new Error(`${method} ${path}: HTTP ${res.status}: ${body.error?.message || "unknown error"}`);
  }
  return body;
}

async function main() {
  const args = process.argv.slice(2);
  const apply = args.includes("--apply");
  const bookPath = args[args.indexOf("--book") + 1];
  const key = process.env.STRIPE_SECRET_KEY;
  if (!key || !bookPath || args.indexOf("--book") < 0) {
    console.error("usage: STRIPE_SECRET_KEY=sk_… node tools/stripe-band-prices.mjs --book <current LCHAT_STRIPE_PRICES json file> [--apply]");
    process.exit(2);
  }
  const { readFileSync } = await import("node:fs");
  const book = JSON.parse(readFileSync(bookPath, "utf8"));
  const act = apply ? "" : "[dry-run] ";
  const out = [];

  for (const tier of book) {
    const spec = BAND_TABLE[tier.key];
    if (!spec) {
      console.error(`! tier ${tier.key}: not in the band table — passing through unchanged`);
      out.push(tier);
      continue;
    }
    // 1. Verify the base Price is the one the table believes it is.
    const base = await stripe(key, "GET", "/v1/prices/" + tier.price);
    if (base.currency !== "eur" || base.unit_amount !== spec.base || base.recurring?.interval !== spec.interval) {
      throw new Error(`tier ${tier.key}: base price ${tier.price} is ${base.unit_amount} ${base.currency}/${base.recurring?.interval}, ` +
        `expected ${spec.base} eur/${spec.interval} — wrong account or stale book; nothing minted`);
    }
    // 2. Backfill tax_behavior while it's still settable (unspecified-only).
    const behavior = spec.business ? "exclusive" : "inclusive";
    if ((base.tax_behavior || "unspecified") === "unspecified") {
      console.error(`${act}set ${tier.price} tax_behavior=${behavior}`);
      if (apply) await stripe(key, "POST", "/v1/prices/" + tier.price, { tax_behavior: behavior });
    } else if (base.tax_behavior !== behavior) {
      console.error(`! tier ${tier.key}: base tax_behavior is ${base.tax_behavior}, wanted ${behavior} — immutable now; fix in the dashboard if it matters`);
    }

    // 3. Each band: find by lookup_key or create on the same product.
    const bands = {};
    for (const [band, cents] of Object.entries(spec.bands)) {
      const lookup = `eleven-${tier.key}-${band}`;
      const existing = await stripe(key, "GET", "/v1/prices?lookup_keys[]=" + encodeURIComponent(lookup) + "&limit=1");
      let priceID = existing.data?.[0]?.id;
      if (priceID) {
        console.error(`${act}${lookup}: exists (${priceID})`);
      } else {
        console.error(`${act}${lookup}: create ${cents}c eur/${spec.interval} tax_behavior=${behavior} on ${base.product}`);
        if (apply) {
          const created = await stripe(key, "POST", "/v1/prices", {
            product: base.product,
            currency: "eur",
            unit_amount: String(cents),
            "recurring[interval]": spec.interval,
            tax_behavior: behavior,
            lookup_key: lookup,
            "metadata[tier]": tier.key,
            "metadata[band]": band,
          });
          priceID = created.id;
        } else {
          priceID = "price_DRYRUN_" + lookup;
        }
      }
      bands[band] = {
        label: priceLabel(cents, spec.interval),
        price: priceID,
        eur: cents / 100,
        net_eur_year: netEURYear(cents, spec.interval),
      };
    }

    // 4. The tier's new book entry: today's fields kept, the band dimension added.
    const entry = {
      ...tier,
      eur: tier.eur || spec.base / 100,
      net_eur_year: tier.net_eur_year ?? netEURYear(spec.base, spec.interval),
      bands,
    };
    if (spec.business) entry.business = true;
    out.push(entry);
  }

  console.error(apply ? "\nthe new LCHAT_STRIPE_PRICES (seal via the vault flow):" : "\nthe book a real run would produce:");
  console.log(JSON.stringify(out));
}

// Import-safe: tests import the pure helpers without running the CLI.
if (import.meta.url === "file://" + process.argv[1]) {
  main().catch((e) => {
    console.error(e.message || e);
    process.exit(1);
  });
}
