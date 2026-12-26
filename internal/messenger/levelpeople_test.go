package messenger

import (
	"context"
	"encoding/json"
	"slices"
	"testing"
	"time"
)

// 🤖 Admins are told who has a payment coming up for a level, and nobody else is.
func TestOnlyAdminsSeeWhosPaying(t *testing.T) {
	_, srv := newTestServer(t)
	srv.pay = &fakePay{}
	tier, bea := seedTierAndMember(t, srv, "Gold", "bea")
	person := func(id string) string { uid, _ := joinTestMember(t, srv, "lp-"+id); return uid }
	free, once, leaving, late := person("free"), person("once"), person("leaving"), person("late")
	pays(t, srv, tier, bea, "sub_bea")
	pays(t, srv, tier, late, "sub_late")
	srv.db.assignTier(tier, free, "admin")
	now := time.Now().Unix()
	for _, ev := range []SubEvent{
		{ExtSub: "pi_once", UserRef: once, Status: "active", AllowCreate: true, Lifetime: true},
		{ExtSub: "sub_leaving", UserRef: leaving, Status: "active", CancelAtPeriodEnd: true, CurrentPeriodEnd: now + 9999, AllowCreate: true},
		{ExtSub: "sub_late", UserRef: late, Status: "past_due", CurrentPeriodEnd: now - 10},
	} {
		ev.TierRef, ev.Created = tier, now+1
		if err := srv.applyWebhookEvent(context.Background(), ev, now); err != nil {
			t.Fatal(err)
		}
	}
	srv.db.setTierPrice(tier, 0, "", "", "") // no longer for sale

	list := func(admin bool) (Tier, string) {
		ts, err := srv.db.listTiers(bea, admin)
		if err != nil || len(ts) != 1 {
			t.Fatal(ts, err)
		}
		out, _ := json.Marshal(ts[0])
		return ts[0], string(out)
	}
	got, _ := list(true)
	want := []string{bea, late}
	slices.Sort(want)
	slices.Sort(got.Paying)
	if len(got.Members) != 5 || !slices.Equal(got.Paying, want) {
		t.Fatalf("paying %q of %q, want %q", got.Paying, got.Members, want)
	}
	if got, out := list(false); got.Paying != nil || !got.Mine {
		t.Fatalf("a member was told: %s", out)
	}
}
