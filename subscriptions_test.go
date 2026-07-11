package main

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"time"
)

// fakePay is a scriptable PayProvider so the entitlement/webhook flow is
// testable end-to-end without touching Stripe. Configured() true so handlers
// don't early-return.
type fakePay struct {
	checkoutURL string
	switched    [][2]string // (extSub, newPriceRef) pairs seen by SwitchLevel
	cancelled   []string
	events      []SubEvent // returned by the next ParseWebhook
}

func (f *fakePay) Configured() bool { return true }
func (f *fakePay) Checkout(context.Context, CheckoutReq) (string, error) {
	return f.checkoutURL, nil
}
func (f *fakePay) Cancel(_ context.Context, sub string) error {
	f.cancelled = append(f.cancelled, sub)
	return nil
}
func (f *fakePay) SwitchLevel(_ context.Context, sub, price, _ string) error {
	f.switched = append(f.switched, [2]string{sub, price})
	return nil
}
func (f *fakePay) CreatePrice(context.Context, string, int, string, string) (string, error) {
	return "price_created", nil
}
func (f *fakePay) PortalURL(context.Context, string, string) (string, error) {
	return "https://portal.example/x", nil
}
func (f *fakePay) ParseWebhook(string, []byte) ([]SubEvent, error) { return f.events, nil }

// mkTierMember seeds a level + a keyed member; returns (tierID, uid).
func seedTierAndMember(t *testing.T, srv *Server, level, label string) (string, string) {
	t.Helper()
	tid, err := srv.db.createTier(level)
	if err != nil {
		t.Fatalf("createTier: %v", err)
	}
	u, err := srv.db.createUser(label)
	if err != nil {
		t.Fatalf("createUser: %v", err)
	}
	if err := srv.db.setUserPublicKey(u, "pub-"+label); err != nil {
		t.Fatalf("setUserPublicKey: %v", err)
	}
	return tid, u
}

// TestEntitlementStateMachine drives applySubEvent through the lifecycle that
// docs/community-and-tiers.md § revocation specifies, with no Stripe.
func TestEntitlementStateMachine(t *testing.T) {
	_, srv := newTestServer(t)
	billingGrace = 30 * 24 * time.Hour
	tid, uid := seedTierAndMember(t, srv, "Gold", "bea")
	now := int64(1_000_000)
	month := int64(30 * 24 * 3600)

	// 1. Active, healthy → access, no end.
	active, err := applySubEvent(srv.db, SubEvent{ExtSub: "sub1", ExtCustomer: "cus1", Status: "active", CurrentPeriodEnd: now + month}, tid, uid, now)
	if err != nil || !active {
		t.Fatalf("active: active=%v err=%v", active, err)
	}
	e, ok := srv.db.memberEntitlement(tid, uid)
	if !ok || e.Status != "active" || e.PaidUntil != now+month || e.GraceDeadline != 0 {
		t.Fatalf("after active: %+v ok=%v", e, ok)
	}

	// 2. Cancel at period end → still active until the period end, then it ends
	// there (no bonus grace).
	active, _ = applySubEvent(srv.db, SubEvent{ExtSub: "sub1", Status: "active", CancelAtPeriodEnd: true, CurrentPeriodEnd: now + month}, tid, uid, now)
	e, _ = srv.db.memberEntitlement(tid, uid)
	if !active || e.Status != "canceled" || e.GraceDeadline != now+month {
		t.Fatalf("cancel-at-period-end: active=%v %+v", active, e)
	}
	// …and past that period end, not active.
	active, _ = applySubEvent(srv.db, SubEvent{ExtSub: "sub1", Status: "active", CancelAtPeriodEnd: true, CurrentPeriodEnd: now}, tid, uid, now+1)
	if active {
		t.Fatalf("cancel past period end should be inactive")
	}

	// 3. Payment failure → 30-day grace from the paid-until, active during it.
	active, _ = applySubEvent(srv.db, SubEvent{ExtSub: "sub1", Status: "past_due", CurrentPeriodEnd: now}, tid, uid, now)
	e, _ = srv.db.memberEntitlement(tid, uid)
	if !active || e.Status != "past_due" || e.GraceDeadline != now+int64(billingGrace.Seconds()) {
		t.Fatalf("past_due: active=%v %+v", active, e)
	}
	if a, _ := applySubEvent(srv.db, SubEvent{ExtSub: "sub1", Status: "past_due", CurrentPeriodEnd: now}, tid, uid, now+int64(billingGrace.Seconds())+1); a {
		t.Fatalf("past grace should be inactive")
	}

	// 4. Outright cancel/delete → inactive, revoke on next sweep.
	active, _ = applySubEvent(srv.db, SubEvent{ExtSub: "sub1", Status: "canceled", Deleted: true, CurrentPeriodEnd: now}, tid, uid, now)
	e, _ = srv.db.memberEntitlement(tid, uid)
	if active || e.GraceDeadline != now {
		t.Fatalf("deleted: active=%v %+v", active, e)
	}
}

// TestBillingSweepRevokes: a membership past its grace deadline is unassigned
// (key + membership dropped) by the sweep; one still in grace is left alone.
func TestBillingSweepRevokes(t *testing.T) {
	_, srv := newTestServer(t)
	tid, uid := seedTierAndMember(t, srv, "Gold", "bea")
	tid2, uid2 := seedTierAndMember(t, srv, "Silver", "cal")
	now := int64(2_000_000)

	// Bea: past grace. Cal: still within grace.
	srv.db.assignTier(tid, uid, "stripe")
	srv.db.grantTierKey(tid, uid, "wrapped-bea")
	srv.db.setEntitlement(Entitlement{TierID: tid, UserID: uid, Status: "past_due", PaidUntil: now - 100, GraceDeadline: now - 1})
	srv.db.assignTier(tid2, uid2, "stripe")
	srv.db.grantTierKey(tid2, uid2, "wrapped-cal")
	srv.db.setEntitlement(Entitlement{TierID: tid2, UserID: uid2, Status: "past_due", PaidUntil: now, GraceDeadline: now + 1000})

	if n := srv.runBillingSweep(now); n != 1 {
		t.Fatalf("sweep revoked %d, want 1", n)
	}
	if srv.db.tierMember(tid, uid) {
		t.Fatalf("Bea should have been revoked")
	}
	if srv.db.tierHolder(tid, uid) {
		t.Fatalf("Bea's key row should be gone")
	}
	if !srv.db.tierMember(tid2, uid2) {
		t.Fatalf("Cal (in grace) should be kept")
	}
}

// TestWebhookActivatesAndMigrates: a checkout activates the membership (assign
// + key prod path via assignTier), and a switch-level event migrates it.
func TestWebhookActivates(t *testing.T) {
	_, srv := newTestServer(t)
	tid, uid := seedTierAndMember(t, srv, "Gold", "bea")
	now := int64(3_000_000)

	// Activate via a normalized subscription event carrying our refs.
	srv.applyWebhookEvent(context.Background(), SubEvent{
		ExtSub: "sub9", ExtCustomer: "cus9", UserRef: uid, TierRef: tid,
		Status: "active", CurrentPeriodEnd: now + 100000,
	}, now)
	if !srv.db.tierMember(tid, uid) {
		t.Fatalf("member not assigned after active webhook")
	}
	e, ok := srv.db.memberEntitlement(tid, uid)
	if !ok || e.Status != "active" || e.ExtSub != "sub9" {
		t.Fatalf("entitlement after activate: %+v ok=%v", e, ok)
	}

	// Switch level: same sub, new tier metadata → old membership dropped, new one on.
	tid2, err := srv.db.createTier("Platinum")
	if err != nil {
		t.Fatalf("createTier: %v", err)
	}
	srv.applyWebhookEvent(context.Background(), SubEvent{
		ExtSub: "sub9", ExtCustomer: "cus9", UserRef: uid, TierRef: tid2,
		Status: "active", CurrentPeriodEnd: now + 100000,
	}, now)
	if srv.db.tierMember(tid, uid) {
		t.Fatalf("old level should be dropped after switch")
	}
	if !srv.db.tierMember(tid2, uid) {
		t.Fatalf("new level should be assigned after switch")
	}

	// A delete revokes.
	srv.applyWebhookEvent(context.Background(), SubEvent{
		ExtSub: "sub9", UserRef: uid, TierRef: tid2, Status: "canceled", Deleted: true,
	}, now)
	if srv.db.tierMember(tid2, uid) {
		t.Fatalf("delete should revoke")
	}
}

// TestSubscribeHandlers exercises the HTTP surface with fakePay: admin sets a
// price, a member subscribes (gets the checkout URL), and cancel routes to the
// provider. Confirms the endpoints are wired + gated.
func TestSubscribeHandlers(t *testing.T) {
	ts, srv := newTestServer(t)
	fake := &fakePay{checkoutURL: "https://pay.example/checkout"}
	srv.pay = fake

	mkUser := func(label string) (tok, uid string) {
		u, err := srv.db.createUser(label)
		if err != nil {
			t.Fatalf("createUser: %v", err)
		}
		if err := srv.db.createKeyInvite("inv-"+label, u, "wrap", testClaimHash, 0); err != nil {
			t.Fatalf("createKeyInvite: %v", err)
		}
		tk, ok, err := srv.db.claimKeyInvite("inv-"+label, label, "", testClaimSecret)
		if err != nil || !ok {
			t.Fatalf("claim: ok=%v err=%v", ok, err)
		}
		if err := srv.db.setUserPublicKey(u, "pub-"+label); err != nil {
			t.Fatalf("setUserPublicKey: %v", err)
		}
		return tk, u
	}
	post := func(path, body string) (int, map[string]any) {
		resp, err := http.Post(ts.URL+path, "application/json", strings.NewReader(body))
		if err != nil {
			t.Fatalf("post %s: %v", path, err)
		}
		defer resp.Body.Close()
		var out map[string]any
		_ = json.NewDecoder(resp.Body).Decode(&out)
		return resp.StatusCode, out
	}

	tokAdmin, uidAdmin := mkUser("Root")
	if err := srv.db.setUserRole(uidAdmin, "admin"); err != nil {
		t.Fatalf("setUserRole: %v", err)
	}
	tokBea, uidBea := mkUser("Bea")
	tid, _ := srv.db.createTier("Gold")

	// A member can't set a price; an admin can (fakePay mints the provider ref).
	if code, _ := post("/api/tiers/"+tid+"/price", `{"token":"`+tokBea+`","cents":500,"currency":"eur","interval":"month"}`); code != 403 {
		t.Fatalf("member set price: %d, want 403", code)
	}
	if code, _ := post("/api/tiers/"+tid+"/price", `{"token":"`+tokAdmin+`","cents":500,"currency":"eur","interval":"month"}`); code != 200 {
		t.Fatalf("admin set price: %d", code)
	}
	cents, _, _, ref, sellable := srv.db.tierPrice(tid)
	if cents != 500 || ref != "price_created" || !sellable {
		t.Fatalf("price stored wrong: %d %q %v", cents, ref, sellable)
	}

	// Member subscribe → checkout URL.
	code, out := post("/api/tiers/"+tid+"/subscribe", `{"token":"`+tokBea+`"}`)
	if code != 200 || out["url"] != "https://pay.example/checkout" {
		t.Fatalf("subscribe: %d %v", code, out)
	}

	// Simulate the webhook activating Bea, then cancel routes to the provider.
	srv.applyWebhookEvent(context.Background(), SubEvent{ExtSub: "s1", ExtCustomer: "c1", UserRef: uidBea, TierRef: tid, Status: "active", CurrentPeriodEnd: 9999999999}, 1000)
	if code, _ := post("/api/tiers/"+tid+"/cancel-subscription", `{"token":"`+tokBea+`"}`); code != 200 {
		t.Fatalf("cancel: %d", code)
	}
	if len(fake.cancelled) != 1 || fake.cancelled[0] != "s1" {
		t.Fatalf("cancel didn't route to provider: %v", fake.cancelled)
	}

	// Dormant provider → subscribe refuses cleanly.
	srv.pay = noPay{}
	if code, _ := post("/api/tiers/"+tid+"/subscribe", `{"token":"`+tokBea+`"}`); code != 503 {
		t.Fatalf("dormant subscribe: %d, want 503", code)
	}
}
