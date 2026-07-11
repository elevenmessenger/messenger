package main

// 🤖 HTTP surface for paid access levels (subscriptions.go). Admin: link the
// Stripe account, set/clear a level's price. Member: subscribe, change level,
// cancel, open the billing portal. Public: the Stripe Connect webhook (its
// signature is the auth). All member/admin routes are token-gated; the whole
// feature is dormant when no payment provider is configured.

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"time"
)

// origin reconstructs this instance's public origin for return URLs.
func (s *Server) origin(r *http.Request) string {
	scheme := "https"
	if r.TLS == nil && !strings.HasPrefix(r.Host, "localhost") && r.Header.Get("X-Forwarded-Proto") != "https" {
		// The router terminates TLS and proxies over a unix socket, so r.TLS is
		// nil in production; trust the forwarded proto, default https.
		if r.Header.Get("X-Forwarded-Proto") == "http" {
			scheme = "http"
		}
	}
	return scheme + "://" + r.Host
}

// postBillingAccount (admin) links the space's Stripe connected account —
// "acct_…", where members' payments land (the admin is merchant of record).
// The full Stripe-hosted onboarding link belongs on the broker (design doc);
// this stores the resulting account id so the feature can be wired now.
func (s *Server) postBillingAccount(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Token   string `json:"token"`
		Account string `json:"account"`
	}
	if json.NewDecoder(r.Body).Decode(&body) != nil {
		httpError(w, http.StatusBadRequest, "bad request")
		return
	}
	if _, ok := s.tierAdmin(w, body.Token); !ok {
		return
	}
	acct := strings.TrimSpace(body.Account)
	if acct != "" && !strings.HasPrefix(acct, "acct_") {
		httpError(w, http.StatusBadRequest, "an account id looks like acct_…")
		return
	}
	if err := s.db.setConfig("stripe_connect_account", acct); err != nil {
		httpError(w, http.StatusInternalServerError, "db error")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// getBillingStatus (admin) reports whether paid levels can be sold here: is a
// provider configured at all, and is the space's connected account linked.
func (s *Server) getBillingStatus(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.tierAdmin(w, r.URL.Query().Get("token")); !ok {
		return
	}
	acct, _, _ := s.db.getConfig("stripe_connect_account")
	_, platform := s.pay.(*stripeConnect) // a real provider is wired at the platform level
	writeJSON(w, http.StatusOK, map[string]any{
		"platform":  platform,                           // Stripe keys present on this box
		"available": s.pay != nil && s.pay.Configured(), // AND this space linked an account
		"account":   acct != "",
	})
}

// postTierPrice (admin) sets or clears a level's subscription price. cents=0
// clears it (admin/invite-only again). When a provider is configured and no
// provider_ref is supplied, a Stripe Price is minted on the admin's account so
// the admin never touches the dashboard.
func (s *Server) postTierPrice(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Token       string `json:"token"`
		Cents       int    `json:"cents"`
		Currency    string `json:"currency"`
		Interval    string `json:"interval"`
		ProviderRef string `json:"provider_ref"`
	}
	if json.NewDecoder(r.Body).Decode(&body) != nil {
		httpError(w, http.StatusBadRequest, "bad request")
		return
	}
	if _, ok := s.tierAdmin(w, body.Token); !ok {
		return
	}
	tierID := r.PathValue("id")
	if !s.db.tierExists(tierID) {
		httpError(w, http.StatusBadRequest, "no such level")
		return
	}
	if body.Cents == 0 { // clear the price → not sellable
		if err := s.db.setTierPrice(tierID, 0, "", "", ""); err != nil {
			httpError(w, http.StatusInternalServerError, "db error")
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
		return
	}
	if body.Cents < 0 || body.Cents > 100_000_00 || (body.Interval != "month" && body.Interval != "year") ||
		len(body.Currency) != 3 {
		httpError(w, http.StatusBadRequest, "bad price")
		return
	}
	ref := strings.TrimSpace(body.ProviderRef)
	if ref == "" && s.pay != nil && s.pay.Configured() {
		created, err := s.pay.CreatePrice(r.Context(), s.db.tierName(tierID), body.Cents, body.Currency, body.Interval)
		if err != nil {
			httpError(w, http.StatusBadGateway, "couldn't set up the price with the payment provider")
			return
		}
		ref = created
	}
	if err := s.db.setTierPrice(tierID, body.Cents, strings.ToLower(body.Currency), body.Interval, ref); err != nil {
		httpError(w, http.StatusInternalServerError, "db error")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// postTierSubscribe (member) starts a checkout for a sellable level. Returns a
// hosted payment URL to send the member to; entitlement is granted by the
// webhook once payment completes.
func (s *Server) postTierSubscribe(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Token string `json:"token"`
	}
	if json.NewDecoder(r.Body).Decode(&body) != nil {
		httpError(w, http.StatusBadRequest, "bad request")
		return
	}
	uid, ok := s.memberFor(w, body.Token)
	if !ok {
		return
	}
	if s.pay == nil || !s.pay.Configured() {
		httpError(w, http.StatusServiceUnavailable, "subscriptions aren't available on this space")
		return
	}
	tierID := r.PathValue("id")
	cents, _, _, ref, sellable := s.db.tierPrice(tierID)
	if !sellable || ref == "" {
		httpError(w, http.StatusBadRequest, "this level isn't for sale")
		return
	}
	_ = cents
	// They must hold a keypair so they can be granted the level key on
	// activation — otherwise they'd pay and see nothing until they publish one.
	if s.db.userPublicKey(uid) == "" {
		httpError(w, http.StatusConflict, "your account is still setting up — try again in a moment")
		return
	}
	origin := s.origin(r)
	u, err := s.pay.Checkout(r.Context(), CheckoutReq{
		TierID: tierID, PriceRef: ref, UserRef: uid,
		SuccessURL: origin + "/?subscribed=1",
		CancelURL:  origin + "/",
	})
	if err != nil {
		httpError(w, http.StatusBadGateway, "couldn't start checkout — try again")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"url": u})
}

// postTierChange (member) switches an existing subscription to a different
// level's price in place (prorated). Body names the target level.
func (s *Server) postTierChange(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Token  string `json:"token"`
		ToTier string `json:"to_tier"`
	}
	if json.NewDecoder(r.Body).Decode(&body) != nil {
		httpError(w, http.StatusBadRequest, "bad request")
		return
	}
	uid, ok := s.memberFor(w, body.Token)
	if !ok {
		return
	}
	if s.pay == nil || !s.pay.Configured() {
		httpError(w, http.StatusServiceUnavailable, "subscriptions aren't available on this space")
		return
	}
	fromTier := r.PathValue("id")
	ent, have := s.db.memberEntitlement(fromTier, uid)
	if !have || ent.ExtSub == "" {
		httpError(w, http.StatusBadRequest, "you don't have a subscription to change")
		return
	}
	_, _, _, ref, sellable := s.db.tierPrice(body.ToTier)
	if !sellable || ref == "" {
		httpError(w, http.StatusBadRequest, "that level isn't for sale")
		return
	}
	if err := s.pay.SwitchLevel(r.Context(), ent.ExtSub, ref, body.ToTier); err != nil {
		httpError(w, http.StatusBadGateway, "couldn't change your plan — try again")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// postTierCancelSub (member) cancels their subscription at period end — access
// continues until the paid period runs out (the webhook flips it to "ending").
func (s *Server) postTierCancelSub(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Token string `json:"token"`
	}
	if json.NewDecoder(r.Body).Decode(&body) != nil {
		httpError(w, http.StatusBadRequest, "bad request")
		return
	}
	uid, ok := s.memberFor(w, body.Token)
	if !ok {
		return
	}
	if s.pay == nil || !s.pay.Configured() {
		httpError(w, http.StatusServiceUnavailable, "subscriptions aren't available on this space")
		return
	}
	ent, have := s.db.memberEntitlement(r.PathValue("id"), uid)
	if !have || ent.ExtSub == "" {
		httpError(w, http.StatusBadRequest, "no subscription to cancel")
		return
	}
	if err := s.pay.Cancel(r.Context(), ent.ExtSub); err != nil {
		httpError(w, http.StatusBadGateway, "couldn't cancel — try again")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// postTierPortal (member) returns a Stripe Billing Portal URL for managing the
// card / invoices / cancellation of their subscription to this level.
func (s *Server) postTierPortal(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Token string `json:"token"`
	}
	if json.NewDecoder(r.Body).Decode(&body) != nil {
		httpError(w, http.StatusBadRequest, "bad request")
		return
	}
	uid, ok := s.memberFor(w, body.Token)
	if !ok {
		return
	}
	if s.pay == nil || !s.pay.Configured() {
		httpError(w, http.StatusServiceUnavailable, "subscriptions aren't available on this space")
		return
	}
	ent, have := s.db.memberEntitlement(r.PathValue("id"), uid)
	if !have || ent.ExtCustomer == "" {
		httpError(w, http.StatusBadRequest, "no subscription to manage")
		return
	}
	u, err := s.pay.PortalURL(r.Context(), ent.ExtCustomer, s.origin(r)+"/")
	if err != nil || u == "" {
		httpError(w, http.StatusBadGateway, "couldn't open billing — try again")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"url": u})
}

// stripeConnectWebhook (public — the signature is the auth) drives entitlement
// off the payment provider's subscription events. Reuses the tier machinery:
// on active, assignTier + a key prod; on lapse/cancel past grace, unassignTier.
func (s *Server) stripeConnectWebhook(w http.ResponseWriter, r *http.Request) {
	if s.pay == nil || !s.pay.Configured() {
		httpError(w, http.StatusNotImplemented, "billing not configured")
		return
	}
	payload, err := io.ReadAll(io.LimitReader(r.Body, 1<<20))
	if err != nil {
		httpError(w, http.StatusBadRequest, "unreadable body")
		return
	}
	events, err := s.pay.ParseWebhook(r.Header.Get("Stripe-Signature"), payload)
	if err != nil {
		httpError(w, http.StatusBadRequest, "bad signature")
		return
	}
	now := time.Now().Unix()
	for _, ev := range events {
		s.applyWebhookEvent(r.Context(), ev, now)
	}
	writeJSON(w, http.StatusOK, map[string]any{"received": true})
}

// applyWebhookEvent resolves the event to (tier, member) and folds it in. A
// checkout.session.completed with no period end just records the ids (an
// immediate customer.subscription.updated carries the dates); the entitlement
// state machine + the tier machinery do the rest.
func (s *Server) applyWebhookEvent(ctx context.Context, ev SubEvent, now int64) {
	tierID, userID := ev.TierRef, ev.UserRef
	if tierID == "" || userID == "" {
		if e, ok := s.db.entitlementBySub(ev.ExtSub); ok {
			tierID, userID = e.TierID, e.UserID
		}
	}
	if tierID == "" || userID == "" || !s.db.tierExists(tierID) {
		return
	}
	// A level switch (SwitchLevel changed the sub's metadata) moves the
	// membership: drop the old level before the new one takes over.
	if prev, ok := s.db.entitlementBySub(ev.ExtSub); ok && prev.TierID != tierID {
		_ = s.db.unassignTier(prev.TierID, userID)
		s.prodTiersChanged(userID)
	}
	active, err := applySubEvent(s.db, ev, tierID, userID, now)
	if err != nil {
		return
	}
	if active {
		_ = s.db.assignTier(tierID, userID, "stripe")
		s.prodTierHolders(tierID, userID) // an online holder wraps the level key to them
		s.prodTiersChanged(userID)
		return
	}
	// Not active: past grace, or an outright cancel/deletion — revoke now
	// (the hourly sweep is the backstop for grace that elapses with no event).
	_ = s.db.unassignTier(tierID, userID)
	s.prodTiersChanged(userID)
}

// memberFor resolves a token to a member user id, writing the error otherwise.
func (s *Server) memberFor(w http.ResponseWriter, token string) (string, bool) {
	if !s.tokenOK(token) {
		httpError(w, http.StatusForbidden, "not a member")
		return "", false
	}
	uid, ok := s.db.deviceTokenUser(token)
	if !ok {
		httpError(w, http.StatusForbidden, "no user for token")
		return "", false
	}
	return uid, true
}
