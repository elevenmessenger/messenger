# Team donations

Open `/donate` or the Donate app. Admins configure it in Admin → access levels
and payments → Donations, or in the app's Configure donations section.

The name can be Donate, Tip jar, Contribute, or another short name. The welcome
script is plain text; blank lines split it into paced bot messages. Each
member's first-open transcript is saved in their encrypted app thread, so
changing the script affects new first opens. Its contribution chip opens the
amount picker. Payments are optional and never grant or change access levels.

Enablement requires the team's existing Stripe billing connection. Choose EUR,
USD or GBP, a minimum of at least 1.00, and a default at or above the minimum.
The maximum is 999,999.99. Optionally open the app after a new member finishes
the welcome flow. Existing members are not prompted on every sign-in.

## Checkout deployment

Set the publishable key matching the existing billing platform secret:

- `LCHAT_STRIPE_CONNECT_PUBLISHABLE_KEY` for Stripe Connect direct charges.
- `LCHAT_STRIPE_MANAGED_PUBLISHABLE_KEY` for managed platform charges.

Set `LCHAT_DONATION_PAYMENT_ORIGIN` to a dedicated HTTPS origin routed to the
same server binary. It must not be a chat, account, or passkey origin. Requests
on this host can only serve `/donations/pay` and its two static assets; chat,
authentication, service-worker and API routes return 404. Stripe's scripts run
there and cannot access chat storage. No chat token or encryption key is sent
to checkout; the payment link carries one PaymentIntent's client secret in its
fragment. Do not share payment links.

The member chooses an amount before any PaymentIntent is created. The server
validates the current policy and applies the existing provider's fee/transfer
calculation. Retries reuse a member-and-account-scoped Stripe idempotency key.
Checkout embeds Stripe's Payment Element (cards, including its authentication
flow). It reads payment status from Stripe before showing success and handles
processing, canceled and failed payments without inventing a receipt.

The existing marketing-site `/donate` remains separate. Team donation metadata
contains no tier reference, so subscription webhooks cannot turn these payments
into paid access. Stripe remains the payment/receipt ledger; no new donor list
or public payment activity is created in chat.

Before enabling in production, exercise Stripe test-mode success, decline,
3DS and reload-after-success in the deployed payment origin and native browser
handoff. Automated tests cover API policy, account routing, fees, retries,
checkout-host separation, amount parsing and first-open transcript retention.

## Operator support

`deploy/ops payments` provides route inspection, isolated-host configuration,
and public DNS/TLS/isolation verification. It never enables donations or
changes Stripe secrets. Use `deploy/ops canary links` with a private output file
for browser automation; one-time links never enter the operator transcript.

The first full-stack verification uses
`test-donations-checkout.fi.dev.11ch.at` and the separate checkout host
`test-payments-donations.fi.dev.11ch.at`. Both remain dev-only. Production
activation requires matching Stripe test-mode verification before switching
to live credentials.

`ops payments test-setup` is restricted to a flagged Helsinki dev canary. It
reuses the dev subscription service's test secret without exporting it, accepts
a test publishable key via `LCHAT_STRIPE_CONNECT_PUBLISHABLE_KEY` (or the local
Stripe CLI profile), and validates the pairing against a disposable, uncharged
PaymentIntent before changing any settings. The probe is canceled on success
or mismatch. A test webhook is reused on repeated runs; its ID is recorded
in the canary env for cleanup when retiring the canary.
