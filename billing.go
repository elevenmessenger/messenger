package main

// Billing rails for cloud-provisioned spaces (Stripe Checkout + webhooks).
//
// A small price book of tiers (Family / Friends / Business — config, not code),
// each a Stripe subscription price that upgrades one space. The entitlement +
// tier land on the space's ledger row: paid spaces don't count against the
// creation quota (allocateSpace), are never reaped, and per-tier powers arrive
// with #561's limits. No metering yet (that's #562).
//
// Privacy invariants (see docs/cloud-provisioner.md § Billing):
//   - We store two opaque Stripe ids, a flag, a tier key, and a period end.
//     Never an email, name, address, or card detail — Stripe holds those,
//     and the operator can see them in Stripe's dashboard. Paying is not
//     anonymous; the invariant is that OUR stores carry no billing identity.
//   - Checkout Sessions are created WITHOUT customer details; the only thing we
//     tell Stripe about a space is its numeric ledger id (client_reference_id +
//     subscription metadata), which is what routes webhook events back to it.
//   - The webhook is the one unauthenticated-by-token public endpoint here; its
//     gate is the signature check (HMAC over the raw payload, à la Stripe).
//
// No Stripe SDK: the surface we use is one form-encoded POST and one HMAC
// verification, which isn't worth a dependency in a single-binary repo.

import (
	"crypto/hmac"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

// billingTier is one purchasable upgrade. key routes (stored in the ledger,
// carried in Stripe metadata); name + label are what members see on the picker
// ("Friends — $4/month") and the badge (name); price is the Stripe price id.
// The display strings live in config, verbatim — the server never asks Stripe
// what a price costs, so a Stripe outage can't take provisioning down with it;
// the checkout charges the real price regardless of what the label claims.
type billingTier struct {
	Key   string `json:"key"`
	Name  string `json:"name"`
	Label string `json:"label"`
	Price string `json:"price"`
	// NetEURYear is what one subscription nets per year after fees — the free
	// pool's revenue input (docs/free-pool.md), keeping the standing property
	// that the server never asks Stripe what a price costs. Optional and
	// additive: entries without it contribute nothing to the pool budget.
	NetEURYear float64 `json:"net_eur_year"`
}

// stripeBilling holds the cloud service's Stripe configuration. nil on a
// deployment that doesn't offer upgrades — billing stays strictly additive.
type stripeBilling struct {
	apiBase       string        // https://api.stripe.com (tests point it at a stub)
	key           string        // secret (restricted) API key
	webhookSecret string        // signing secret for the webhook endpoint
	tiers         []billingTier // the price book, in display order
	portalConfig  string        // optional Billing Portal configuration id
	client        *http.Client
}

// tier looks a purchasable tier up by key.
func (b *stripeBilling) tier(key string) (billingTier, bool) {
	for _, t := range b.tiers {
		if t.Key == key {
			return t, true
		}
	}
	return billingTier{}, false
}

// tierByPrice maps a Stripe price id back to its tier — how a Billing Portal
// plan switch reaches the ledger (the subscription's PRICE is the truth; its
// metadata still carries the tier bought at the original checkout).
func (b *stripeBilling) tierByPrice(priceID string) (billingTier, bool) {
	for _, t := range b.tiers {
		if t.Price == priceID {
			return t, true
		}
	}
	return billingTier{}, false
}

// publicTiers is what listings expose: everything a picker needs. (Price ids
// aren't secret, but clients have no use for them — keys route instead.)
func (b *stripeBilling) publicTiers() []map[string]string {
	out := make([]map[string]string, 0, len(b.tiers))
	for _, t := range b.tiers {
		out = append(out, map[string]string{"key": t.Key, "name": t.Name, "label": t.Label})
	}
	return out
}

// newStripeBilling wires billing from config. All-empty → nil (billing off);
// partial or malformed config is a deployment mistake and errors rather than
// half-working. pricesJSON is a JSON array of billingTier.
func newStripeBilling(key, webhookSecret, pricesJSON, apiBase string) (*stripeBilling, error) {
	if key == "" && webhookSecret == "" && pricesJSON == "" {
		return nil, nil
	}
	if key == "" || webhookSecret == "" || pricesJSON == "" {
		return nil, fmt.Errorf("partial Stripe config: LCHAT_STRIPE_SECRET_KEY, LCHAT_STRIPE_WEBHOOK_SECRET and LCHAT_STRIPE_PRICES must all be set (or none)")
	}
	var tiers []billingTier
	if err := json.Unmarshal([]byte(pricesJSON), &tiers); err != nil {
		return nil, fmt.Errorf("LCHAT_STRIPE_PRICES: %w (want a JSON array of {key,name,label,price})", err)
	}
	if len(tiers) == 0 {
		return nil, fmt.Errorf("LCHAT_STRIPE_PRICES: no tiers configured")
	}
	seen := map[string]bool{}
	for _, t := range tiers {
		if t.Key == "" || t.Name == "" || t.Label == "" || t.Price == "" {
			return nil, fmt.Errorf("LCHAT_STRIPE_PRICES: tier %+v is missing a field (need key, name, label, price)", t)
		}
		if seen[t.Key] {
			return nil, fmt.Errorf("LCHAT_STRIPE_PRICES: duplicate tier key %q", t.Key)
		}
		seen[t.Key] = true
	}
	return &stripeBilling{
		apiBase:       strings.TrimRight(apiBase, "/"),
		key:           key,
		webhookSecret: webhookSecret,
		tiers:         tiers,
		client:        &http.Client{Timeout: 30 * time.Second},
	}, nil
}

// checkoutHandler: POST /api/instances/{host}/checkout — mint a Stripe Checkout
// link to upgrade one space. Caller-token gated like every provisioning route,
// and ownership-checked against the ledger exactly like deletion: only the
// (caller, requester) pair that created a space can start a checkout for it.
func (s *cloudServer) checkoutHandler(w http.ResponseWriter, r *http.Request) {
	callerID := r.Context().Value(callerKey{}).(string)
	if s.billing == nil {
		writeControlErr(w, http.StatusNotImplemented, "billing_unavailable", "this provisioner does not offer upgrades")
		return
	}
	host := strings.ToLower(strings.TrimSpace(r.PathValue("host")))
	var req struct {
		Requester  string `json:"requester"`
		Tier       string `json:"tier"`
		SuccessURL string `json:"success_url"`
		CancelURL  string `json:"cancel_url"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 64<<10)).Decode(&req); err != nil {
		writeControlErr(w, http.StatusBadRequest, "bad_request", "invalid JSON body")
		return
	}
	req.Requester = strings.TrimSpace(req.Requester)
	if req.Requester == "" || !validRedirectURL(req.SuccessURL) || !validRedirectURL(req.CancelURL) {
		writeControlErr(w, http.StatusBadRequest, "bad_request", "requester, success_url and cancel_url required")
		return
	}
	tier, ok := s.billing.tier(req.Tier)
	if !ok {
		writeControlErr(w, http.StatusBadRequest, "bad_request", "unknown tier")
		return
	}
	id, owned, err := s.db.spaceOwned(callerID, req.Requester, host)
	if err != nil {
		writeControlErr(w, http.StatusInternalServerError, "checkout_failed", "db error")
		return
	}
	if !owned {
		writeControlErr(w, http.StatusNotFound, "not_found", "no such space for this account")
		return
	}
	if ent, err := s.db.spaceEntitlement(id); err != nil {
		writeControlErr(w, http.StatusInternalServerError, "checkout_failed", "db error")
		return
	} else if ent != entFree {
		writeControlErr(w, http.StatusConflict, "already_upgraded", "this space is already upgraded")
		return
	}
	checkoutURL, err := s.billing.createCheckoutSession(id, tier, req.SuccessURL, req.CancelURL)
	if err != nil {
		log.Printf("cloud: checkout for %s (id %d, tier %s): %v", host, id, tier.Key, err)
		writeControlErr(w, http.StatusBadGateway, "checkout_failed", "couldn't start the checkout — please try again")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"url": checkoutURL})
}

// portalHandler: POST /api/instances/{host}/portal — mint a Stripe Billing
// Portal session for one UPGRADED space, so its payer can cancel, change
// card, or read invoices on Stripe's hosted page. Same gates as checkout:
// caller token + ledger ownership. Portals are per-space by construction —
// each space is its own Stripe customer (checkout sends no customer identity,
// so there is nothing to merge across spaces, deliberately).
func (s *cloudServer) portalHandler(w http.ResponseWriter, r *http.Request) {
	callerID := r.Context().Value(callerKey{}).(string)
	if s.billing == nil {
		writeControlErr(w, http.StatusNotImplemented, "billing_unavailable", "this provisioner does not offer upgrades")
		return
	}
	host := strings.ToLower(strings.TrimSpace(r.PathValue("host")))
	var req struct {
		Requester string `json:"requester"`
		ReturnURL string `json:"return_url"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 8<<10)).Decode(&req); err != nil {
		writeControlErr(w, http.StatusBadRequest, "bad_request", "invalid JSON body")
		return
	}
	req.Requester = strings.TrimSpace(req.Requester)
	if req.Requester == "" || !validRedirectURL(req.ReturnURL) {
		writeControlErr(w, http.StatusBadRequest, "bad_request", "requester and return_url required")
		return
	}
	id, owned, err := s.db.spaceOwned(callerID, req.Requester, host)
	if err != nil {
		writeControlErr(w, http.StatusInternalServerError, "portal_failed", "db error")
		return
	}
	if !owned {
		writeControlErr(w, http.StatusNotFound, "not_found", "no such space for this account")
		return
	}
	customer, err := s.db.spaceCustomer(id)
	if err != nil {
		writeControlErr(w, http.StatusInternalServerError, "portal_failed", "db error")
		return
	}
	if customer == "" {
		writeControlErr(w, http.StatusConflict, "not_subscribed", "this space has no subscription to manage")
		return
	}
	portalURL, err := s.billing.createPortalSession(customer, req.ReturnURL)
	if err != nil {
		log.Printf("cloud: portal for %s (id %d): %v", host, id, err)
		writeControlErr(w, http.StatusBadGateway, "portal_failed", "couldn't open the billing page — please try again")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"url": portalURL})
}

// createPortalSession asks Stripe for a hosted Billing Portal page. The
// optional portal configuration id (LCHAT_STRIPE_PORTAL_CONFIG) pins which
// dashboard-defined feature set the portal shows; unset uses Stripe's default.
func (b *stripeBilling) createPortalSession(customer, returnURL string) (string, error) {
	form := url.Values{}
	form.Set("customer", customer)
	form.Set("return_url", returnURL)
	if b.portalConfig != "" {
		form.Set("configuration", b.portalConfig)
	}
	req, err := http.NewRequest("POST", b.apiBase+"/v1/billing_portal/sessions", strings.NewReader(form.Encode()))
	if err != nil {
		return "", err
	}
	req.Header.Set("Authorization", "Bearer "+b.key)
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	resp, err := b.client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	var body struct {
		URL   string `json:"url"`
		Error struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&body); err != nil {
		return "", fmt.Errorf("stripe: HTTP %d (unparseable body)", resp.StatusCode)
	}
	if resp.StatusCode != http.StatusOK || body.URL == "" {
		return "", fmt.Errorf("stripe: HTTP %d: %s", resp.StatusCode, body.Error.Message)
	}
	return body.URL, nil
}

// validRedirectURL admits the http(s) URLs a checkout may bounce back to. The
// caller is a trusted home server, so this is belt-and-suspenders, not policy.
func validRedirectURL(raw string) bool {
	u, err := url.Parse(raw)
	return err == nil && (u.Scheme == "https" || u.Scheme == "http") && u.Host != ""
}

// createCheckoutSession asks Stripe for a hosted Checkout page. The space's
// ledger id rides in client_reference_id (routes checkout.session.completed)
// and in the subscription's metadata (routes every later subscription event);
// the tier key rides in the session metadata so completion records what was
// bought.
func (b *stripeBilling) createCheckoutSession(spaceID int64, tier billingTier, successURL, cancelURL string) (string, error) {
	id := strconv.FormatInt(spaceID, 10)
	form := url.Values{}
	form.Set("mode", "subscription")
	form.Set("line_items[0][price]", tier.Price)
	form.Set("line_items[0][quantity]", "1")
	form.Set("client_reference_id", id)
	form.Set("metadata[tier]", tier.Key)
	form.Set("subscription_data[metadata][space_id]", id)
	form.Set("subscription_data[metadata][tier]", tier.Key)
	form.Set("success_url", successURL)
	form.Set("cancel_url", cancelURL)

	req, err := http.NewRequest("POST", b.apiBase+"/v1/checkout/sessions", strings.NewReader(form.Encode()))
	if err != nil {
		return "", err
	}
	req.Header.Set("Authorization", "Bearer "+b.key)
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	resp, err := b.client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	var body struct {
		URL   string `json:"url"`
		Error struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&body); err != nil {
		return "", fmt.Errorf("stripe: HTTP %d (unparseable body)", resp.StatusCode)
	}
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("stripe: HTTP %d: %s", resp.StatusCode, body.Error.Message)
	}
	if body.URL == "" {
		return "", fmt.Errorf("stripe: session created but no url in response")
	}
	return body.URL, nil
}

// ---- webhook -------------------------------------------------------------------

// stripeSigTolerance bounds how stale a webhook's signed timestamp may be —
// Stripe's own recommended replay window.
const stripeSigTolerance = 5 * time.Minute

// stripeWebhookHandler: POST /api/stripe/webhook — the events that move a
// space's entitlement. Public (Stripe's servers call it); the signature IS the
// auth. Unknown event types 200 so the endpoint's Stripe-side config can list
// more than we handle; a DB failure 500s so Stripe retries; an event for a
// space we can't find 200s (retrying can never make it findable).
func (s *cloudServer) stripeWebhookHandler(w http.ResponseWriter, r *http.Request) {
	if s.billing == nil {
		writeControlErr(w, http.StatusNotImplemented, "billing_unavailable", "billing is not configured")
		return
	}
	payload, err := io.ReadAll(io.LimitReader(r.Body, 1<<20))
	if err != nil {
		writeControlErr(w, http.StatusBadRequest, "bad_request", "unreadable body")
		return
	}
	if !verifyStripeSignature(payload, r.Header.Get("Stripe-Signature"), s.billing.webhookSecret, time.Now()) {
		writeControlErr(w, http.StatusBadRequest, "bad_signature", "webhook signature verification failed")
		return
	}
	var ev struct {
		Type string `json:"type"`
		Data struct {
			Object json.RawMessage `json:"object"`
		} `json:"data"`
	}
	if err := json.Unmarshal(payload, &ev); err != nil {
		writeControlErr(w, http.StatusBadRequest, "bad_request", "invalid event JSON")
		return
	}

	switch {
	case ev.Type == "checkout.session.completed":
		err = s.handleCheckoutCompleted(ev.Data.Object)
	case strings.HasPrefix(ev.Type, "customer.subscription."):
		err = s.handleSubscriptionEvent(ev.Type, ev.Data.Object)
	default:
		// Not ours — acknowledged, never retried.
	}
	if err != nil {
		log.Printf("cloud: webhook %s: %v", ev.Type, err)
		writeControlErr(w, http.StatusInternalServerError, "webhook_failed", "event processing failed")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"received": true})
}

// handleCheckoutCompleted flips a space to paid the moment its checkout
// finishes, recording the opaque customer + subscription ids that route every
// later event.
func (s *cloudServer) handleCheckoutCompleted(raw json.RawMessage) error {
	var obj struct {
		Mode              string            `json:"mode"`
		ClientReferenceID string            `json:"client_reference_id"`
		Customer          string            `json:"customer"`
		Subscription      string            `json:"subscription"`
		Metadata          map[string]string `json:"metadata"`
	}
	if err := json.Unmarshal(raw, &obj); err != nil {
		return err
	}
	if obj.Mode != "subscription" {
		return nil // not an upgrade checkout
	}
	id, err := strconv.ParseInt(obj.ClientReferenceID, 10, 64)
	if err != nil {
		log.Printf("cloud: webhook checkout.session.completed without a space reference (%q) — ignoring", obj.ClientReferenceID)
		return nil
	}
	switch err := s.db.markSpacePaid(id, obj.Customer, obj.Subscription, obj.Metadata["tier"]); err {
	case nil:
		log.Printf("cloud: space id %d upgraded (checkout complete, tier %s)", id, obj.Metadata["tier"])
		s.pushQuotaByID(id)       // raise the space's storage cap to its new tier
		s.pushReplicationByID(id) // move it onto its tier's durability rung
		return nil
	case sql.ErrNoRows:
		log.Printf("cloud: webhook checkout for unknown space id %d — ignoring", id)
		return nil // deleted since checkout began; retrying won't resurrect it
	default:
		return err
	}
}

// handleSubscriptionEvent tracks the subscription for the life of the upgrade:
// updates refresh the paid flag + period end, deletion drops the space back to
// free. The reaper never sees paid spaces (spacesOlderThan filters them), and a
// lapsed space just becomes an ordinary free one — lapse handling beyond that
// (backup-link mail via Stripe) is later work, by design.
func (s *cloudServer) handleSubscriptionEvent(evType string, raw json.RawMessage) error {
	var obj struct {
		ID                string            `json:"id"`
		Status            string            `json:"status"`
		CancelAtPeriodEnd bool              `json:"cancel_at_period_end"`
		Metadata          map[string]string `json:"metadata"`
		// Stripe API versions ≥2025-03-31 moved current_period_end from the
		// subscription to its items; accept either shape.
		CurrentPeriodEnd int64 `json:"current_period_end"`
		Items            struct {
			Data []struct {
				CurrentPeriodEnd int64 `json:"current_period_end"`
				Price            struct {
					ID string `json:"id"`
				} `json:"price"`
			} `json:"data"`
		} `json:"items"`
	}
	if err := json.Unmarshal(raw, &obj); err != nil {
		return err
	}

	id, err := strconv.ParseInt(obj.Metadata["space_id"], 10, 64)
	if err != nil {
		var ok bool
		if id, ok, err = s.db.findSpaceBySubscription(obj.ID); err != nil {
			return err
		} else if !ok {
			log.Printf("cloud: webhook %s for unknown subscription %s — ignoring", evType, obj.ID)
			return nil
		}
	}

	ent := entFree
	if evType != "customer.subscription.deleted" {
		// past_due keeps access through Stripe's dunning window — losing the
		// space the day a card expires would be hostile; unpaid/canceled ends it.
		switch obj.Status {
		case "active", "trialing", "past_due":
			ent = entPaid
		}
	}
	paidUntil := obj.CurrentPeriodEnd
	// The subscription's current PRICE names the tier — a Billing Portal plan
	// switch changes the price but never the checkout-time metadata, so the
	// price is the truth and metadata only ever seeded the first value.
	tier := ""
	for _, item := range obj.Items.Data {
		if item.CurrentPeriodEnd > paidUntil {
			paidUntil = item.CurrentPeriodEnd
		}
		if t, ok := s.billing.tierByPrice(item.Price.ID); ok {
			tier = t.Key
		}
	}

	switch err := s.db.setEntitlementTier(id, ent, tier, paidUntil, obj.CancelAtPeriodEnd); err {
	case nil:
		log.Printf("cloud: space id %d entitlement → %s (tier %s, subscription %s, cancelling=%v)", id, ent, tier, obj.Status, obj.CancelAtPeriodEnd)
		s.pushQuotaByID(id)       // entitlement/tier moved — re-apply the matching cap
		s.pushReplicationByID(id) // and the matching durability rung (lapse = back to free's)
		return nil
	case sql.ErrNoRows:
		log.Printf("cloud: webhook %s for unknown space id %d — ignoring", evType, id)
		return nil
	default:
		return err
	}
}

// verifyStripeSignature checks a Stripe-Signature header against the raw
// payload: HMAC-SHA256(secret, "<t>.<payload>") must match one of the v1
// signatures, and t must be within the replay tolerance of now. Pure (now is a
// parameter) so tests can pin time.
func verifyStripeSignature(payload []byte, header, secret string, now time.Time) bool {
	var ts string
	var sigs [][]byte
	for _, part := range strings.Split(header, ",") {
		k, v, ok := strings.Cut(strings.TrimSpace(part), "=")
		if !ok {
			continue
		}
		switch k {
		case "t":
			ts = v
		case "v1":
			if sig, err := hex.DecodeString(v); err == nil {
				sigs = append(sigs, sig)
			}
		}
	}
	t, err := strconv.ParseInt(ts, 10, 64)
	if err != nil || len(sigs) == 0 {
		return false
	}
	if d := now.Sub(time.Unix(t, 0)); d > stripeSigTolerance || d < -stripeSigTolerance {
		return false
	}
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(ts))
	mac.Write([]byte("."))
	mac.Write(payload)
	want := mac.Sum(nil)
	for _, sig := range sigs {
		if hmac.Equal(sig, want) {
			return true
		}
	}
	return false
}
