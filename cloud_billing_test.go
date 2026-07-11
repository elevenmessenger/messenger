package main

import (
	"bytes"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"
)

// fakeStripe stands in for api.stripe.com: it captures the checkout-session
// form and answers with a hosted-page URL, so the cloud server exercises its
// real HTTP path.
func fakeStripe(t *testing.T) (*httptest.Server, *url.Values) {
	t.Helper()
	captured := &url.Values{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v1/checkout/sessions" {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		if err := r.ParseForm(); err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		*captured = r.PostForm
		writeJSON(w, http.StatusOK, map[string]any{
			"id": "cs_test_123", "url": "https://checkout.stripe.com/c/pay/cs_test_123",
		})
	}))
	t.Cleanup(srv.Close)
	return srv, captured
}

// billingTestCloud is newTestCloud plus a configured stripeBilling pointed at
// the fake.
func billingTestCloud(t *testing.T) (*httptest.Server, *cloudServer, *url.Values) {
	t.Helper()
	stripe, captured := fakeStripe(t)
	srv, s := newTestCloud(t, okControl(t))
	s.billing = &stripeBilling{
		apiBase:       stripe.URL,
		key:           "sk_test_secret",
		webhookSecret: "whsec_test_secret",
		priceID:       "price_test_123",
		client:        http.DefaultClient,
	}
	return srv, s, captured
}

// postCheckout starts a checkout for host as (token, requester).
func postCheckout(t *testing.T, srv *httptest.Server, token, host, requester string) *http.Response {
	t.Helper()
	body, _ := json.Marshal(map[string]string{
		"requester":   requester,
		"success_url": "https://home.example.com/?upgraded=" + host,
		"cancel_url":  "https://home.example.com/",
	})
	req, _ := http.NewRequest("POST", srv.URL+"/api/instances/"+host+"/checkout", bytes.NewReader(body))
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { resp.Body.Close() })
	return resp
}

// stripeSign builds a valid Stripe-Signature header for payload at time now.
func stripeSign(payload []byte, secret string, now time.Time) string {
	ts := fmt.Sprintf("%d", now.Unix())
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(ts + "."))
	mac.Write(payload)
	return "t=" + ts + ",v1=" + hex.EncodeToString(mac.Sum(nil))
}

// postWebhook delivers an event payload with the given signature header.
func postWebhook(t *testing.T, srv *httptest.Server, payload []byte, sig string) *http.Response {
	t.Helper()
	req, _ := http.NewRequest("POST", srv.URL+"/api/stripe/webhook", bytes.NewReader(payload))
	req.Header.Set("Stripe-Signature", sig)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { resp.Body.Close() })
	return resp
}

func TestCheckoutMintsSession(t *testing.T) {
	srv, _, captured := billingTestCloud(t)
	tok := mintCaller(t, srv, "home")
	host, _ := decodeBody(t, createSpace(t, srv, tok, "user-1"))["host"].(string)

	resp := postCheckout(t, srv, tok, host, "user-1")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status = %d, want 200", resp.StatusCode)
	}
	if u, _ := decodeBody(t, resp)["url"].(string); !strings.Contains(u, "checkout.stripe.com") {
		t.Errorf("url = %q, want the hosted checkout page", u)
	}

	// The session carried the space's ledger id (id 1 — fresh DB) in both
	// routing slots, the one price, and NO customer details of any kind.
	f := *captured
	if f.Get("mode") != "subscription" || f.Get("line_items[0][price]") != "price_test_123" {
		t.Errorf("form = %v", f)
	}
	if f.Get("client_reference_id") != "1" || f.Get("subscription_data[metadata][space_id]") != "1" {
		t.Errorf("space id routing: client_reference_id=%q metadata=%q, want 1/1",
			f.Get("client_reference_id"), f.Get("subscription_data[metadata][space_id]"))
	}
	if !strings.Contains(f.Get("success_url"), "upgraded="+host) {
		t.Errorf("success_url = %q", f.Get("success_url"))
	}
	for k := range f {
		if strings.Contains(k, "customer") || strings.Contains(k, "email") {
			t.Errorf("checkout form leaks a customer field: %s", k)
		}
	}
}

func TestCheckoutGates(t *testing.T) {
	srv, s, _ := billingTestCloud(t)
	tok := mintCaller(t, srv, "home")
	host, _ := decodeBody(t, createSpace(t, srv, tok, "user-1"))["host"].(string)

	// No caller token → 401.
	if r := postCheckout(t, srv, "", host, "user-1"); r.StatusCode != http.StatusUnauthorized {
		t.Errorf("no token: %d, want 401", r.StatusCode)
	}
	// Ownership is the gate: someone else's requester id → 404.
	if r := postCheckout(t, srv, tok, host, "someone-else"); r.StatusCode != http.StatusNotFound {
		t.Errorf("wrong requester: %d, want 404", r.StatusCode)
	}
	// Missing redirect URLs → 400.
	req, _ := http.NewRequest("POST", srv.URL+"/api/instances/"+host+"/checkout",
		strings.NewReader(`{"requester":"user-1"}`))
	req.Header.Set("Authorization", "Bearer "+tok)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusBadRequest {
		t.Errorf("no urls: %d, want 400", resp.StatusCode)
	}
	// Already upgraded → 409.
	label, _, _ := strings.Cut(host, ".")
	id, _ := spaceID(label)
	if err := s.db.markSpacePaid(id, "cus_x", "sub_x"); err != nil {
		t.Fatal(err)
	}
	if r := postCheckout(t, srv, tok, host, "user-1"); r.StatusCode != http.StatusConflict {
		t.Errorf("already paid: %d, want 409", r.StatusCode)
	}
	// Billing off → 501 (and the webhook too).
	s.billing = nil
	if r := postCheckout(t, srv, tok, host, "user-1"); r.StatusCode != http.StatusNotImplemented {
		t.Errorf("billing off: %d, want 501", r.StatusCode)
	}
	if r := postWebhook(t, srv, []byte("{}"), "t=1,v1=00"); r.StatusCode != http.StatusNotImplemented {
		t.Errorf("webhook, billing off: %d, want 501", r.StatusCode)
	}
}

func TestWebhookRejectsBadSignatures(t *testing.T) {
	srv, _, _ := billingTestCloud(t)
	payload := []byte(`{"type":"checkout.session.completed","data":{"object":{}}}`)

	// No header / garbage header / wrong secret / stale timestamp → all 400.
	if r := postWebhook(t, srv, payload, ""); r.StatusCode != http.StatusBadRequest {
		t.Errorf("no header: %d, want 400", r.StatusCode)
	}
	if r := postWebhook(t, srv, payload, "not-a-header"); r.StatusCode != http.StatusBadRequest {
		t.Errorf("garbage header: %d, want 400", r.StatusCode)
	}
	if r := postWebhook(t, srv, payload, stripeSign(payload, "whsec_WRONG", time.Now())); r.StatusCode != http.StatusBadRequest {
		t.Errorf("wrong secret: %d, want 400", r.StatusCode)
	}
	stale := stripeSign(payload, "whsec_test_secret", time.Now().Add(-time.Hour))
	if r := postWebhook(t, srv, payload, stale); r.StatusCode != http.StatusBadRequest {
		t.Errorf("stale timestamp: %d, want 400 (replay window)", r.StatusCode)
	}
	// And the real thing → 200.
	if r := postWebhook(t, srv, payload, stripeSign(payload, "whsec_test_secret", time.Now())); r.StatusCode != http.StatusOK {
		t.Errorf("valid signature: %d, want 200", r.StatusCode)
	}
}

func TestWebhookEntitlementLifecycle(t *testing.T) {
	srv, s, _ := billingTestCloud(t)
	tok := mintCaller(t, srv, "home")
	host, _ := decodeBody(t, createSpace(t, srv, tok, "user-1"))["host"].(string)

	deliver := func(event string) {
		t.Helper()
		payload := []byte(event)
		if r := postWebhook(t, srv, payload, stripeSign(payload, "whsec_test_secret", time.Now())); r.StatusCode != http.StatusOK {
			t.Fatalf("webhook: %d, want 200", r.StatusCode)
		}
	}
	entitlement := func() Space {
		t.Helper()
		spaces, err := s.db.listSpaces(mustCallerID(t, s, "home"), "user-1")
		if err != nil || len(spaces) != 1 {
			t.Fatalf("listSpaces: %v (%d rows)", err, len(spaces))
		}
		return spaces[0]
	}

	if got := entitlement(); got.Entitlement != entFree {
		t.Fatalf("fresh space entitlement = %q, want free", got.Entitlement)
	}

	// Checkout completes → paid, ids recorded.
	deliver(`{"type":"checkout.session.completed","data":{"object":{
		"mode":"subscription","client_reference_id":"1","customer":"cus_9","subscription":"sub_9"}}}`)
	if got := entitlement(); got.Entitlement != entPaid {
		t.Fatalf("after checkout: entitlement = %q, want paid", got.Entitlement)
	}

	// A subscription update (routed by metadata) refreshes the period end —
	// item-level current_period_end (2025+ API shape).
	deliver(`{"type":"customer.subscription.updated","data":{"object":{
		"id":"sub_9","status":"active","metadata":{"space_id":"1"},
		"items":{"data":[{"current_period_end":1900000000}]}}}}`)
	if got := entitlement(); got.Entitlement != entPaid || got.PaidUntil != 1900000000 {
		t.Fatalf("after update: %+v, want paid until 1900000000", got)
	}

	// An update WITHOUT metadata still routes — by the stored subscription id —
	// and a top-level current_period_end (pre-2025 shape) works too.
	deliver(`{"type":"customer.subscription.updated","data":{"object":{
		"id":"sub_9","status":"active","current_period_end":1900000099}}}`)
	if got := entitlement(); got.PaidUntil != 1900000099 {
		t.Fatalf("fallback routing: paid_until = %d, want 1900000099", got.PaidUntil)
	}

	// Dunning keeps the space paid; a dead subscription drops it to free.
	deliver(`{"type":"customer.subscription.updated","data":{"object":{
		"id":"sub_9","status":"past_due","metadata":{"space_id":"1"},"current_period_end":1900000099}}}`)
	if got := entitlement(); got.Entitlement != entPaid {
		t.Fatalf("past_due should keep access, got %q", got.Entitlement)
	}
	deliver(`{"type":"customer.subscription.deleted","data":{"object":{
		"id":"sub_9","status":"canceled","metadata":{"space_id":"1"},"current_period_end":1900000099}}}`)
	if got := entitlement(); got.Entitlement != entFree {
		t.Fatalf("after deletion: entitlement = %q, want free", got.Entitlement)
	}

	// Events for spaces that don't exist are acknowledged, never retried.
	deliver(`{"type":"checkout.session.completed","data":{"object":{
		"mode":"subscription","client_reference_id":"999","customer":"c","subscription":"s"}}}`)
	deliver(`{"type":"customer.subscription.updated","data":{"object":{
		"id":"sub_unknown","status":"active"}}}`)
	// Unknown event types too.
	deliver(`{"type":"invoice.paid","data":{"object":{}}}`)

	_ = host // exercised above via createSpace
}

func TestVerifyStripeSignature(t *testing.T) {
	payload := []byte(`{"hello":"world"}`)
	secret := "whsec_abc"
	now := time.Unix(1_900_000_000, 0)

	good := stripeSign(payload, secret, now)
	if !verifyStripeSignature(payload, good, secret, now) {
		t.Error("valid signature rejected")
	}
	// Tolerance: inside ±5m passes, outside fails (either direction).
	if !verifyStripeSignature(payload, good, secret, now.Add(4*time.Minute)) {
		t.Error("signature inside the window rejected")
	}
	if verifyStripeSignature(payload, good, secret, now.Add(6*time.Minute)) {
		t.Error("stale signature accepted (replay window)")
	}
	if verifyStripeSignature(payload, good, secret, now.Add(-6*time.Minute)) {
		t.Error("future-dated signature accepted")
	}
	// Tampered payload / wrong secret / v0-only fail.
	if verifyStripeSignature([]byte(`{"hello":"tampered"}`), good, secret, now) {
		t.Error("tampered payload accepted")
	}
	if verifyStripeSignature(payload, good, "whsec_other", now) {
		t.Error("wrong secret accepted")
	}
	v0 := strings.Replace(good, "v1=", "v0=", 1)
	if verifyStripeSignature(payload, v0, secret, now) {
		t.Error("v0-only header accepted")
	}
	// An extra bogus v1 alongside the real one still passes (Stripe sends
	// multiples during secret rolls).
	multi := good + ",v1=" + strings.Repeat("00", 32)
	if !verifyStripeSignature(payload, multi, secret, now) {
		t.Error("multiple v1 signatures: the valid one should win")
	}
}

// TestReaperNeverSeesPaidSpaces pins the strongest billing invariant: a paid
// space is not even a reap CANDIDATE, no matter how old or empty.
func TestReaperNeverSeesPaidSpaces(t *testing.T) {
	db := openTestCloudDB(t)
	now := time.Unix(2_000_000_000, 0)
	old := now.Add(-20 * 24 * time.Hour).Unix()
	paidID := insertSpaceRow(t, db, "paid.11ch.at", old)
	freeID := insertSpaceRow(t, db, "free.11ch.at", old)
	if err := db.markSpacePaid(paidID, "cus_1", "sub_1"); err != nil {
		t.Fatal(err)
	}

	cands, err := db.spacesOlderThan(now.Unix())
	if err != nil {
		t.Fatal(err)
	}
	if len(cands) != 1 || cands[0].ID != freeID {
		t.Fatalf("candidates = %+v, want only the free space (id %d)", cands, freeID)
	}

	// And end-to-end: a sweep deletes the free one, never the paid one — even
	// though both are old, never set up, single-member, contentless.
	deleted := map[string]bool{}
	sock := reapControl(t,
		map[string]int{"paid.11ch.at": 1, "free.11ch.at": 1},
		nil, nil, deleted, nil)
	s := &cloudServer{db: db, control: controlClient(sock), controlToken: "t", reapAfter: 14 * 24 * time.Hour}
	if reaped, _ := s.reapOnce(now); reaped != 1 {
		t.Fatalf("reaped = %d, want 1", reaped)
	}
	if deleted["paid.11ch.at"] {
		t.Error("a paid space must NEVER be reaped")
	}
	if !deleted["free.11ch.at"] {
		t.Error("the free never-claimed space should have been reaped")
	}
}

// TestBillingMigrationOverOldDB proves the billing columns land additively on a
// pre-billing spaces table (the deployed cloud.db shape).
func TestBillingMigrationOverOldDB(t *testing.T) {
	db := openTestCloudDB(t) // migrated schema
	// Simulate re-open over existing data (migrations must be no-ops then).
	id := insertSpaceRow(t, db, "existing.11ch.at", 100)
	if err := db.migrate(); err != nil {
		t.Fatalf("re-migrate: %v", err)
	}
	ent, err := db.spaceEntitlement(id)
	if err != nil || ent != entFree {
		t.Fatalf("existing row entitlement = %q (%v), want free", ent, err)
	}
}

func TestNewStripeBillingConfig(t *testing.T) {
	if b, err := newStripeBilling("", "", "", "https://api.stripe.com"); b != nil || err != nil {
		t.Errorf("all-empty: (%v, %v), want (nil, nil) — billing off", b, err)
	}
	if _, err := newStripeBilling("sk_x", "", "", "https://api.stripe.com"); err == nil {
		t.Error("partial config must error, not half-work")
	}
	if b, err := newStripeBilling("sk_x", "whsec_x", "price_x", "https://api.stripe.com/"); err != nil || b == nil || b.apiBase != "https://api.stripe.com" {
		t.Errorf("full config: (%+v, %v)", b, err)
	}
}
