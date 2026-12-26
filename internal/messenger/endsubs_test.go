package messenger

import (
	"context"
	"errors"
	"log"
	"net/http"
	"net/http/httptest"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

// 🤖 Being taken out of a paid level ends what's paid for it (endsubs.go). Stripe
// is always made up here.

// ending waits for the run that was started, and gives back what was asked of
// Stripe and which subscriptions are still to end.
func ending(t *testing.T, srv *Server, pay *fakePay) (asked, left []string) {
	t.Helper()
	for i := 0; srv.endingSoon.Load() && i < 200; i++ {
		time.Sleep(5 * time.Millisecond)
	}
	time.Sleep(10 * time.Millisecond)
	srv.endingSubs.Lock()
	defer srv.endingSubs.Unlock()
	todo, err := srv.db.subsToEnd()
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range todo {
		left = append(left, e.extSub)
	}
	pay.mu.Lock()
	defer pay.mu.Unlock()
	asked, pay.asked = pay.asked, nil
	slices.Sort(asked)
	slices.Sort(left)
	return asked, left
}

func same(t *testing.T, what string, got []string, want ...string) {
	t.Helper()
	if !slices.Equal(got, want) {
		t.Fatalf("%s: got %q, want %q", what, got, want)
	}
}

func pays(t *testing.T, srv *Server, tier, user, sub string) {
	t.Helper()
	now := time.Now().Unix()
	ev := SubEvent{ExtSub: sub, ExtCustomer: "cus_" + user, TierRef: tier, UserRef: user, Status: "active", CurrentPeriodEnd: now + 86400, Created: now, AllowCreate: true}
	if err := srv.applyWebhookEvent(context.Background(), ev, now); err != nil {
		t.Fatal(err)
	}
	if !srv.db.tierMember(tier, user) {
		t.Fatalf("%s isn't in the level they pay for", user)
	}
}

func TestEveryWayOutEndsTheSubscription(t *testing.T) {
	ts, srv := newTestServer(t)
	pay := &fakePay{}
	srv.pay = pay
	admin, adminTok := joinTestMember(t, srv, "es-admin")
	srv.db.sql.Exec("UPDATE users SET role = 'admin' WHERE id = ?", admin)
	tier, _ := srv.db.createTier("Gold")
	other, _ := srv.db.createTier("Silver")
	person := func(id string) string { uid, _ := joinTestMember(t, srv, "es-"+id); return uid }
	do := func(method, path, body string) {
		t.Helper()
		req, _ := http.NewRequest(method, ts.URL+path, strings.NewReader(body))
		req.Header.Set("Authorization", "Bearer "+adminTok)
		resp, err := http.DefaultClient.Do(req)
		if err != nil || resp.StatusCode != http.StatusOK {
			t.Fatalf("%s %s: %v %v", method, path, resp, err)
		}
	}
	tok := `{"token":"` + adminTok + `"`

	// Somebody nothing happens to, all the way through.
	bystander := person("bystander")
	pays(t, srv, other, bystander, "sub_other")

	out := person("out")
	pays(t, srv, tier, out, "sub_out")
	do("POST", "/api/tiers/"+tier+"/remove", tok+`,"user_id":"`+out+`"}`)
	asked, left := ending(t, srv, pay)
	same(t, "out of the level", asked, "acct_now sub_out")
	same(t, "still to end", left)

	// Paying, and put in by the admin as well.
	both := person("both")
	srv.db.assignTier(tier, both, "admin")
	pays(t, srv, tier, both, "sub_both")
	do("POST", "/api/tiers/"+tier+"/remove", tok+`,"user_id":"`+both+`"}`)
	if srv.db.tierMember(tier, both) {
		t.Fatal("still in the level")
	}
	asked, _ = ending(t, srv, pay)
	same(t, "put in as well", asked, "acct_now sub_both")

	// Put in only by the admin, and somebody who paid once.
	free, once := person("free"), person("once")
	srv.db.assignTier(tier, free, "admin")
	now := time.Now().Unix()
	if err := srv.applyWebhookEvent(context.Background(), SubEvent{ExtSub: "pi_once", TierRef: tier, UserRef: once, Status: "active", Created: now, AllowCreate: true, Lifetime: true}, now); err != nil {
		t.Fatal(err)
	}
	for _, uid := range []string{free, once} {
		do("POST", "/api/tiers/"+tier+"/remove", tok+`,"user_id":"`+uid+`"}`)
	}
	asked, left = ending(t, srv, pay)
	same(t, "nothing to end", asked)
	same(t, "nothing to end", left)

	// Out of the space, from both levels.
	gone := person("gone")
	pays(t, srv, tier, gone, "sub_gone1")
	pays(t, srv, other, gone, "sub_gone2")
	do("POST", "/api/admin/users/"+gone+"/remove", `{"member":true}`)
	asked, _ = ending(t, srv, pay)
	same(t, "out of the space", asked, "acct_now sub_gone1", "acct_now sub_gone2")

	banned := person("banned")
	pays(t, srv, tier, banned, "sub_banned")
	do("POST", "/api/admin/users/"+banned+"/ban", `{}`)
	asked, _ = ending(t, srv, pay)
	same(t, "banned", asked, "acct_now sub_banned")

	// The level goes, with everyone who pays for it.
	pays(t, srv, tier, person("a"), "sub_a")
	pays(t, srv, tier, person("b"), "sub_b")
	do("DELETE", "/api/tiers/"+tier, tok+`}`)
	asked, left = ending(t, srv, pay)
	same(t, "the level's gone", asked, "acct_now sub_a", "acct_now sub_b")
	same(t, "still to end", left)

	if ent, ok := srv.db.memberEntitlement(other, bystander); !ok || ent.ExtSub != "sub_other" {
		t.Fatalf("somebody else's changed: %+v", ent)
	}
}

func TestAnEndSurvivesStripeBeingDown(t *testing.T) {
	_, srv := newTestServer(t)
	pay := &fakePay{down: map[string]bool{"all": true}}
	srv.pay = pay
	tier, first := seedTierAndMember(t, srv, "Gold", "first")
	pays(t, srv, tier, first, "sub_first")
	if err := srv.leaving(func() error { return srv.db.removeUser(first) }); err != nil {
		t.Fatal(err)
	}
	_, left := ending(t, srv, pay)
	same(t, "Stripe's down", left, "sub_first")

	// Nothing about them is left but that, and it's in the database.
	if srv.db.userExists(first) || srv.db.tierMember(tier, first) {
		t.Fatal("they should be gone")
	}
	srv.runBillingSweep(time.Now().Unix())
	asked, left := ending(t, srv, pay)
	same(t, "an hour later", asked, "acct_now sub_first")
	same(t, "still down", left, "sub_first")

	// One that never works doesn't keep the others waiting, however many.
	pay.down = map[string]bool{"sub_first": true}
	for _, id := range []string{"b", "c", "d", "e", "f", "g"} {
		srv.db.queueSub("sub_"+id, "acct_now")
	}
	if n := srv.endSubs(); n != 6 {
		t.Fatalf("%d ended, want 6", n)
	}
	pay.down = nil
	srv.runBillingSweep(time.Now().Unix())
	_, left = ending(t, srv, pay)
	same(t, "back again", left)
	pay.asked = nil
	srv.runBillingSweep(time.Now().Unix())
	asked, _ = ending(t, srv, pay)
	same(t, "and not asked about again", asked)

	// When Stripe can't be reached at all, a run gives up after five.
	pay.down = map[string]bool{"all": true}
	for _, id := range []string{"1", "2", "3", "4", "5", "6", "7"} {
		srv.db.queueSub("sub_"+id, "acct_now")
	}
	srv.endSubs()
	asked, _ = ending(t, srv, pay)
	if len(asked) != 5 {
		t.Fatalf("asked %d times", len(asked))
	}

	// With no key on this server there's nobody to ask, and nothing is lost.
	srv.pay = noPay{}
	srv.endSubs()
	if todo, _ := srv.db.subsToEnd(); len(todo) != 7 || todo[len(todo)-1].tries != 1 {
		t.Fatalf("%+v", todo)
	}
}

func TestNoWayBackInOnAnEndedSubscription(t *testing.T) {
	_, srv := newTestServer(t)
	pay := &fakePay{down: map[string]bool{"all": true}, subStates: map[string]SubEvent{}}
	srv.pay = pay
	tier, uid := seedTierAndMember(t, srv, "Gold", "bea")
	pays(t, srv, tier, uid, "sub_1")
	srv.leaving(func() error { return srv.db.removeFromTier(tier, uid) })
	ending(t, srv, pay)

	now := time.Now().Unix()
	ev := SubEvent{ExtSub: "sub_1", TierRef: tier, UserRef: uid, Status: "active", CurrentPeriodEnd: now + 9999, Created: now, AllowCreate: true}
	receipt := ev
	receipt.Checkout = true
	pay.subStates["sub_1"] = ev
	for _, again := range []SubEvent{ev, receipt} {
		if err := srv.applyWebhookEvent(context.Background(), again, now); err != nil || srv.db.tierMember(tier, uid) {
			t.Fatalf("let back in: %v", err)
		}
		asked, _ := ending(t, srv, pay)
		same(t, "tried again when Stripe was heard from", asked, "acct_now sub_1")
	}

	// Stripe says it's gone, whoever ended it.
	ev.Deleted, ev.AllowCreate = true, false
	if err := srv.applyWebhookEvent(context.Background(), ev, now); err != nil {
		t.Fatal(err)
	}
	asked, left := ending(t, srv, pay)
	same(t, "nothing more to ask", asked)
	same(t, "nothing left", left)
	ev.Deleted, ev.AllowCreate = false, true
	srv.applyWebhookEvent(context.Background(), ev, now)
	if asked, _ = ending(t, srv, pay); len(asked) != 0 || srv.db.tierMember(tier, uid) {
		t.Fatal("a message from before it ended did something")
	}

	// Paying again is a new subscription, and lets them in.
	pays(t, srv, tier, uid, "sub_2")
}

func TestACheckoutFinishedTooLateIsEnded(t *testing.T) {
	_, srv := newTestServer(t)
	pay := &fakePay{subStates: map[string]SubEvent{}}
	srv.pay = pay
	mark, err := srv.db.billingSpaceID()
	if again, _ := srv.db.billingSpaceID(); err != nil || mark == "" || again != mark {
		t.Fatalf("the space's mark: %q %q %v", mark, again, err)
	}
	tier, uid := seedTierAndMember(t, srv, "Gold", "bea")
	dead, _ := srv.db.createTier("Gone")
	srv.db.deleteTier(dead)
	now := time.Now().Unix()

	for _, c := range []struct {
		name string
		ev   SubEvent
		want []string
	}{
		{"they had left the space", SubEvent{TierRef: tier, UserRef: "nobody", SpaceID: mark, AllowCreate: true}, []string{"acct_now sub_0"}},
		{"the level was deleted", SubEvent{TierRef: dead, UserRef: uid, SpaceID: mark, AllowCreate: true}, []string{"acct_now sub_1"}},
		{"only the receipt came", SubEvent{TierRef: dead, UserRef: uid, SpaceID: mark, AllowCreate: true, Checkout: true}, []string{"acct_now sub_2"}},
		{"only a renewal came", SubEvent{TierRef: dead, UserRef: uid, SpaceID: mark}, []string{"acct_now sub_3"}},
		{"another space on the same account", SubEvent{TierRef: "theirs", UserRef: "their member", SpaceID: "another", AllowCreate: true}, nil},
		{"one from before there was a mark", SubEvent{TierRef: "theirs", UserRef: "their member", AllowCreate: true}, nil},
		{"it has ended", SubEvent{TierRef: dead, UserRef: uid, SpaceID: mark, Deleted: true}, nil},
		{"a one-time purchase", SubEvent{TierRef: dead, UserRef: uid, SpaceID: mark, AllowCreate: true, Lifetime: true}, nil},
	} {
		i := map[bool]string{true: "x"}[c.want == nil]
		if c.want != nil {
			i = c.want[0][len("acct_now sub_"):]
		}
		c.ev.ExtSub, c.ev.Status, c.ev.Created, c.ev.CurrentPeriodEnd = "sub_"+i, "active", now, now+9999
		pay.subStates[c.ev.ExtSub] = c.ev
		if err := srv.applyWebhookEvent(context.Background(), c.ev, now); err != nil {
			t.Fatalf("%s: %v", c.name, err)
		}
		asked, left := ending(t, srv, pay)
		same(t, c.name, asked, c.want...)
		same(t, c.name, left)
	}
}

func TestMovingLevelEndsNothing(t *testing.T) {
	_, srv := newTestServer(t)
	pay := &fakePay{}
	srv.pay = pay
	tier, uid := seedTierAndMember(t, srv, "Gold", "bea")
	other, _ := srv.db.createTier("Silver")
	pays(t, srv, tier, uid, "sub_1")
	now := time.Now().Unix()
	if err := srv.applyWebhookEvent(context.Background(), SubEvent{ExtSub: "sub_1", TierRef: other, UserRef: uid, Status: "active", CurrentPeriodEnd: now + 9999, Created: now + 1}, now); err != nil {
		t.Fatal(err)
	}
	if srv.db.tierMember(tier, uid) || !srv.db.tierMember(other, uid) {
		t.Fatal("they should have moved")
	}
	asked, left := ending(t, srv, pay)
	same(t, "moved", asked)
	same(t, "moved", left)
}

// A space that has moved to another Stripe account leaves its subscriptions on
// the old one, and that's where they have to be ended.
func TestTheAccountASubscriptionIsOn(t *testing.T) {
	ts, srv := newTestServer(t)
	admin, tok := joinTestMember(t, srv, "ac-admin")
	srv.db.sql.Exec("UPDATE users SET role = 'admin' WHERE id = ?", admin)
	pay := &fakePay{}
	srv.pay = pay
	tier, uid := seedTierAndMember(t, srv, "Gold", "bea")
	srv.db.setConfig("stripe_connect_account", "acct_before")
	pays(t, srv, tier, uid, "sub_1")
	srv.db.sql.Exec("UPDATE user_tiers SET ext_account = ''") // as one from before this was kept
	if r := postJSON(t, ts.URL+"/api/admin/billing/account", `{"token":"`+tok+`","account":"acct_after"}`); r.StatusCode != http.StatusOK {
		t.Fatal(r.StatusCode)
	}
	srv.leaving(func() error { return srv.db.removeFromTier(tier, uid) })
	asked, _ := ending(t, srv, pay)
	same(t, "on the old one", asked, "acct_before sub_1")

	pays(t, srv, tier, uid, "sub_2")
	srv.db.sql.Exec("UPDATE user_tiers SET ext_account = ''")
	pay.account = "acct_after"
	srv.leaving(func() error { return srv.db.removeFromTier(tier, uid) })
	asked, _ = ending(t, srv, pay)
	same(t, "not known, so the one used now", asked, "acct_after sub_2")
}

// Not being on an account is an end only where it was sold. Anywhere else it may
// still be charged for, so it stays on the list and a person is told.
func TestNotBeingOnAGuessedAccountIsntAnEnd(t *testing.T) {
	_, srv := newTestServer(t)
	pay := &fakePay{}
	srv.pay = pay
	tier, uid := seedTierAndMember(t, srv, "Gold", "bea")
	unknown := func() { srv.db.sql.Exec("UPDATE user_tiers SET ext_account = ''") }
	out := func() ([]string, []string) {
		t.Helper()
		if err := srv.leaving(func() error { return srv.db.removeFromTier(tier, uid) }); err != nil {
			t.Fatal(err)
		}
		return ending(t, srv, pay)
	}

	pays(t, srv, tier, uid, "sub_sold")
	pay.missing = map[string]bool{"acct_now sub_sold": true}
	_, left := out()
	same(t, "it was sold there", left)

	pays(t, srv, tier, uid, "sub_old")
	unknown()
	pay.missing = map[string]bool{"acct_now sub_old": true, "acct_was sub_old": true}
	said := logged(t)
	asked, left := out()
	same(t, "a guess", asked, "acct_now sub_old")
	same(t, "a guess", left, "sub_old")
	if got := said(); !strings.Contains(got, "SOMEONE HAS TO LOOK: sub_old") || !strings.Contains(got, `"acct_now"`) {
		t.Fatalf("nobody was told: %q", got)
	}

	// The account it was on when the space moved is only a guess as well, both for
	// one that's waiting and for one that's still in use.
	uid2, _ := joinTestMember(t, srv, "gu-two")
	pays(t, srv, tier, uid2, "sub_two")
	unknown()
	srv.db.rememberAccount("acct_was")
	pay.missing["acct_was sub_two"] = true
	uid = uid2
	asked, left = out()
	same(t, "the one before", asked, "acct_was sub_old", "acct_was sub_two")
	same(t, "the one before", left, "sub_old", "sub_two")

	// Many of those aren't Stripe being out of reach: the rest still get their turn.
	for _, id := range []string{"1", "2", "3", "4", "5"} {
		srv.db.queueSub("sub_g"+id, "")
		pay.missing["acct_now sub_g"+id] = true
	}
	srv.db.sql.Exec("UPDATE ending_subs SET queued_at = 1")
	srv.db.queueSub("sub_last", "acct_now")
	if n := srv.endSubs(); n != 1 {
		t.Fatalf("%d ended, want the last one", n)
	}

	// Once Stripe mentions one, where it is isn't a guess any more.
	now := time.Now().Unix()
	pay.missing = map[string]bool{"acct_now sub_old": true}
	srv.applyWebhookEvent(context.Background(), SubEvent{ExtSub: "sub_old", TierRef: tier, UserRef: uid, Status: "active", Created: now}, now)
	asked, left = ending(t, srv, pay)
	if !slices.Contains(asked, "acct_now sub_old") || len(left) != 0 {
		t.Fatalf("asked %q, left %q", asked, left)
	}
}

// Where Eleven takes the payments, that's where one is most likely to be, whatever
// account of their own the space had before.
func TestTheGuessWithManagedPayments(t *testing.T) {
	ts, srv := newTestServer(t)
	admin, tok := joinTestMember(t, srv, "mp-admin")
	srv.db.sql.Exec("UPDATE users SET role = 'admin' WHERE id = ?", admin)
	var mu sync.Mutex
	var named []string
	stripe := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		named = append(named, r.Method+" "+r.Header.Get("Stripe-Account"))
		mu.Unlock()
		w.Write([]byte(`{"status":"canceled"}`))
	}))
	defer stripe.Close()
	srv.pay = newTestPlatform(t, srv, stripe.URL)
	srv.db.setConfig("stripe_connect_account", "acct_own")
	tier, uid := seedTierAndMember(t, srv, "Gold", "bea")

	for i, moves := range []bool{false, true} {
		pays(t, srv, tier, uid, "sub_"+strconv.Itoa(i))
		srv.db.sql.Exec("UPDATE user_tiers SET ext_account = ''")
		if moves {
			if r := postJSON(t, ts.URL+"/api/admin/billing/account", `{"token":"`+tok+`","account":"acct_other"}`); r.StatusCode != http.StatusOK {
				t.Fatal(r.StatusCode)
			}
		}
		srv.leaving(func() error { return srv.db.removeFromTier(tier, uid) })
		_, left := ending(t, srv, &fakePay{})
		same(t, "still to end", left)
	}
	mu.Lock()
	defer mu.Unlock()
	same(t, "none is named", named, "DELETE ", "DELETE ")
}

// Some can never work. Each is logged three times, and then once a day.
func TestOneThatNeverWorksDoesntFillTheLog(t *testing.T) {
	_, srv := newTestServer(t)
	srv.pay = &fakePay{down: map[string]bool{"sub_down": true}, missing: map[string]bool{"acct_now sub_lost": true}}
	srv.db.queueSub("sub_down", "acct_now")
	srv.db.queueSub("sub_lost", "")
	said := logged(t)
	count := func(what string, want int) {
		t.Helper()
		got := said()
		for _, id := range []string{"sub_down", "sub_lost"} {
			if n := strings.Count(got, id); n != want {
				t.Fatalf("%s: %s logged %d times, want %d", what, id, n, want)
			}
		}
	}
	for range 24 {
		srv.endSubs()
	}
	count("a day of tries", 3)
	srv.db.sql.Exec("UPDATE ending_subs SET logged_at = logged_at - 86400")
	for range 24 {
		srv.endSubs()
	}
	count("the next day", 1)
	if todo, _ := srv.db.subsToEnd(); len(todo) != 2 || todo[0].tries != 48 {
		t.Fatalf("it goes on being tried: %+v", todo)
	}
}

// logged gives back what has been logged since it was last asked.
func logged(t *testing.T) func() string {
	t.Helper()
	var mu sync.Mutex
	var b strings.Builder
	was := log.Writer()
	log.SetOutput(writerFunc(func(p []byte) (int, error) {
		mu.Lock()
		defer mu.Unlock()
		return b.Write(p)
	}))
	t.Cleanup(func() { log.SetOutput(was) })
	return func() string {
		mu.Lock()
		defer mu.Unlock()
		s := b.String()
		b.Reset()
		return s
	}
}

type writerFunc func([]byte) (int, error)

func (f writerFunc) Write(p []byte) (int, error) { return f(p) }

func TestAskingStripeToEndOne(t *testing.T) {
	_, srv := newTestServer(t)
	type reply struct {
		code int
		body string
	}
	const none = `{"error":{"code":"resource_missing"}}`
	for _, c := range []struct {
		name        string
		del, get    reply
		gone, asked bool // asked: it had to look it up
	}{
		{"ended now", reply{200, `{"status":"canceled"}`}, reply{}, true, false},
		{"had ended already", reply{404, none}, reply{200, `{"status":"canceled"}`}, true, true},
		{"never paid for in time", reply{400, `{"error":{"code":"x"}}`}, reply{200, `{"status":"incomplete_expired"}`}, true, true},
		{"not known there", reply{404, none}, reply{404, none}, false, true},
		{"still running", reply{429, `{"error":{"code":"rate_limit"}}`}, reply{200, `{"status":"active"}`}, false, true},
		{"not allowed", reply{403, `{"error":{"code":"account_invalid"}}`}, reply{403, `{"error":{"code":"account_invalid"}}`}, false, true},
		{"something in the way", reply{404, `<html>`}, reply{}, false, false},
		{"broken", reply{500, `{}`}, reply{500, `{}`}, false, true},
	} {
		var calls []string
		stripe := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			calls = append(calls, r.Method+" "+r.URL.RequestURI()+" "+r.Header.Get("Stripe-Account")+" "+r.Header.Get("Authorization"))
			a := c.del
			if r.Method == "GET" {
				a = c.get
			}
			w.WriteHeader(a.code)
			w.Write([]byte(a.body))
		}))
		p := &stripeConnect{db: srv.db, key: "sk_test", apiBase: stripe.URL, client: stripe.Client()}
		err := p.End(context.Background(), "acct_1", "sub_1")
		stripe.Close()
		if (err == nil) != c.gone || errors.Is(err, errNoSuchSub) != (c.name == "not known there") {
			t.Fatalf("%s: %v", c.name, err)
		}
		want := []string{"DELETE /v1/subscriptions/sub_1 acct_1 Bearer sk_test"}
		if c.asked {
			want = append(want, "GET /v1/subscriptions/sub_1 acct_1 Bearer sk_test")
		}
		same(t, c.name, calls, want...)
	}

	p := &stripeConnect{db: srv.db, key: "sk_test", apiBase: "http://127.0.0.1:1", client: http.DefaultClient}
	if p.End(context.Background(), "acct_1", "sub_1") == nil {
		t.Fatal("no answer isn't an end")
	}
	if p.End(context.Background(), "", "sub_1") == nil {
		t.Fatal("with no account there's nowhere to ask")
	}
	stripe, _, headers := fakePlatformStripe(t)
	m := newTestPlatform(t, srv, stripe.URL)
	if err := m.End(context.Background(), m.Account(), "sub_1"); err == nil || len(*headers) != 0 {
		t.Fatalf("on Eleven's own account none is named: %v %v", err, *headers)
	}
	if !errors.Is(noPay{}.End(context.Background(), "acct_1", "sub_1"), errBillingOff) {
		t.Fatal("no Stripe here")
	}
}

// The mark has to be on the subscription as well as the checkout: later messages
// only carry the subscription's own.
func TestCheckoutsCarryTheSpacesMark(t *testing.T) {
	ts, srv := newTestServer(t)
	stripe, form, _ := fakePlatformStripe(t)
	for name, p := range map[string]PayProvider{
		"theirs":  &stripeConnect{db: srv.db, key: "sk_test", apiBase: stripe.URL, client: stripe.Client()},
		"managed": newTestPlatform(t, srv, stripe.URL),
	} {
		srv.db.setConfig("stripe_connect_account", "acct_1")
		srv.db.setConfig("stripe_express_account", "acct_2")
		srv.pay = p
		_, tok := joinTestMember(t, srv, "cm-"+name)
		tier, _ := srv.db.createTier(name)
		mark, _ := srv.db.billingSpaceID()
		for interval, on := range map[string]string{"month": "subscription_data", "once": "payment_intent_data"} {
			*form = url.Values{}
			srv.db.setTierPrice(tier, 1500, "eur", interval, "price_1")
			if r := postJSON(t, ts.URL+"/api/tiers/"+tier+"/subscribe", `{"token":"`+tok+`"}`); r.StatusCode != http.StatusOK {
				t.Fatalf("%s %s: %d", name, interval, r.StatusCode)
			}
			if form.Get("metadata[space_id]") != mark || form.Get(on+"[metadata][space_id]") != mark {
				t.Fatalf("%s %s: %v", name, interval, *form)
			}
		}
	}
}
