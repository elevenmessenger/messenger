package main

// Billing rails for cloud-provisioned spaces (Stripe Checkout + webhooks).
//
// This is deliberately just the rails — no price book, no tiers, no metering
// (that's issues #561/#562). One subscription price upgrades one space; the
// entitlement lands as a flag on the space's ledger row, where the reaper (and
// later, per-space limits) read it.
//
// Privacy invariants (see docs/cloud-provisioner.md § Billing):
//   - We store two opaque Stripe ids, a flag, and a period end. Never an email,
//     name, address, or card detail — Stripe holds those; payment deanonymizes
//     only on Stripe's side (#562's honest residual).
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

// stripeBilling holds the cloud service's Stripe configuration. nil on a
// deployment that doesn't offer upgrades — billing stays strictly additive.
type stripeBilling struct {
	apiBase       string // https://api.stripe.com (tests point it at a stub)
	key           string // secret (restricted) API key
	webhookSecret string // signing secret for the webhook endpoint
	priceID       string // the one subscription price (slice 1: no price book)
	client        *http.Client
}

// newStripeBilling wires billing from config. All-empty → nil (billing off);
// partial config is a deployment mistake and errors rather than half-working.
func newStripeBilling(key, webhookSecret, priceID, apiBase string) (*stripeBilling, error) {
	if key == "" && webhookSecret == "" && priceID == "" {
		return nil, nil
	}
	if key == "" || webhookSecret == "" || priceID == "" {
		return nil, fmt.Errorf("partial Stripe config: LCHAT_STRIPE_SECRET_KEY, LCHAT_STRIPE_WEBHOOK_SECRET and LCHAT_STRIPE_PRICE_ID must all be set (or none)")
	}
	return &stripeBilling{
		apiBase:       strings.TrimRight(apiBase, "/"),
		key:           key,
		webhookSecret: webhookSecret,
		priceID:       priceID,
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
	checkoutURL, err := s.billing.createCheckoutSession(id, req.SuccessURL, req.CancelURL)
	if err != nil {
		log.Printf("cloud: checkout for %s (id %d): %v", host, id, err)
		writeControlErr(w, http.StatusBadGateway, "checkout_failed", "couldn't start the checkout — please try again")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"url": checkoutURL})
}

// validRedirectURL admits the http(s) URLs a checkout may bounce back to. The
// caller is a trusted home server, so this is belt-and-suspenders, not policy.
func validRedirectURL(raw string) bool {
	u, err := url.Parse(raw)
	return err == nil && (u.Scheme == "https" || u.Scheme == "http") && u.Host != ""
}

// createCheckoutSession asks Stripe for a hosted Checkout page. The space's
// ledger id rides in client_reference_id (routes checkout.session.completed)
// and in the subscription's metadata (routes every later subscription event).
func (b *stripeBilling) createCheckoutSession(spaceID int64, successURL, cancelURL string) (string, error) {
	id := strconv.FormatInt(spaceID, 10)
	form := url.Values{}
	form.Set("mode", "subscription")
	form.Set("line_items[0][price]", b.priceID)
	form.Set("line_items[0][quantity]", "1")
	form.Set("client_reference_id", id)
	form.Set("subscription_data[metadata][space_id]", id)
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
		Mode              string `json:"mode"`
		ClientReferenceID string `json:"client_reference_id"`
		Customer          string `json:"customer"`
		Subscription      string `json:"subscription"`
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
	switch err := s.db.markSpacePaid(id, obj.Customer, obj.Subscription); err {
	case nil:
		log.Printf("cloud: space id %d upgraded (checkout complete)", id)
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
		ID       string            `json:"id"`
		Status   string            `json:"status"`
		Metadata map[string]string `json:"metadata"`
		// Stripe API versions ≥2025-03-31 moved current_period_end from the
		// subscription to its items; accept either shape.
		CurrentPeriodEnd int64 `json:"current_period_end"`
		Items            struct {
			Data []struct {
				CurrentPeriodEnd int64 `json:"current_period_end"`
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
	for _, item := range obj.Items.Data {
		if item.CurrentPeriodEnd > paidUntil {
			paidUntil = item.CurrentPeriodEnd
		}
	}

	switch err := s.db.setEntitlement(id, ent, paidUntil); err {
	case nil:
		log.Printf("cloud: space id %d entitlement → %s (subscription %s)", id, ent, obj.Status)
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
