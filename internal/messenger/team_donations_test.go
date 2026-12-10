package messenger

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
)

func TestTeamDonationsPolicyAndPayment(t *testing.T) {
	ts, s := newTestServer(t)
	admin := mintDeviceToken(t, s.db, "donation-admin")
	uid, _ := s.db.deviceTokenUser(admin)
	if err := s.db.setUserRole(uid, "admin"); err != nil {
		t.Fatal(err)
	}
	member := mintDeviceToken(t, s.db, "donor")
	var forms []url.Values
	var accounts, ids []string
	stripe := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v1/payment_intents" {
			t.Errorf("unexpected Stripe path: %s", r.URL.Path)
		}
		_ = r.ParseForm()
		forms = append(forms, r.PostForm)
		accounts = append(accounts, r.Header.Get("Stripe-Account"))
		ids = append(ids, r.Header.Get("Idempotency-Key"))
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"client_secret":"pi_test_secret_test"}`))
	}))
	defer stripe.Close()
	s.pay = &stripeConnect{db: s.db, key: "sk_test", apiBase: stripe.URL, client: stripe.Client()}
	t.Setenv("LCHAT_STRIPE_CONNECT_PUBLISHABLE_KEY", "pk_test_platform")
	t.Setenv("LCHAT_DONATION_PAYMENT_ORIGIN", "https://payments.example")
	post := func(path string, body any) (int, map[string]any) {
		t.Helper()
		raw, _ := json.Marshal(body)
		resp, err := http.Post(ts.URL+path, "application/json", bytes.NewReader(raw))
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		var out map[string]any
		_ = json.NewDecoder(resp.Body).Decode(&out)
		return resp.StatusCode, out
	}
	settings := map[string]any{"token": admin, "enabled": true, "currency": "eur", "minimum_minor": 100, "default_minor": 1100, "presentation_blob": "encrypted-script", "open_on_join": true}
	if code, _ := post("/api/admin/donations", settings); code != 409 {
		t.Fatalf("unconnected enable = %d", code)
	}
	if err := s.db.setConfig("stripe_connect_account", "acct_team123"); err != nil {
		t.Fatal(err)
	}
	settings["token"] = member
	if code, _ := post("/api/admin/donations", settings); code != 403 {
		t.Fatalf("member config = %d", code)
	}
	settings["token"] = admin
	for _, patch := range []map[string]any{{"minimum_minor": 99}, {"default_minor": 99}, {"default_minor": 100000000}, {"currency": "jpy"}} {
		bad := map[string]any{}
		for k, v := range settings {
			bad[k] = v
		}
		for k, v := range patch {
			bad[k] = v
		}
		if code, _ := post("/api/admin/donations", bad); code != 400 {
			t.Fatalf("bad settings %v = %d", patch, code)
		}
	}
	if code, out := post("/api/admin/donations", settings); code != 200 {
		t.Fatalf("save = %d %v", code, out)
	}
	c, err := s.donationSettings()
	if err != nil || !c.OpenOnJoin || c.PresentationBlob != "encrypted-script" {
		t.Fatalf("stored = %+v, %v", c, err)
	}
	payment := map[string]any{"token": member, "amount_minor": 1100, "request_id": "donation-request-1234"}
	for _, amount := range []int{-1, 0, 99, 100000000} {
		payment["amount_minor"] = amount
		if code, _ := post("/api/donations/intent", payment); code != 400 {
			t.Fatalf("amount %d = %d", amount, code)
		}
	}
	payment["amount_minor"] = 1100
	payment["token"] = "bad"
	if code, _ := post("/api/donations/intent", payment); code != 403 {
		t.Fatalf("unauth payment = %d", code)
	}
	payment["token"] = member
	for i := 0; i < 2; i++ {
		code, out := post("/api/donations/intent", payment)
		if code != 200 || out["client_secret"] != "pi_test_secret_test" || out["account"] != "acct_team123" {
			t.Fatalf("payment = %d %v", code, out)
		}
	}
	if len(forms) != 2 || accounts[0] != "acct_team123" || ids[0] == "" || ids[0] != ids[1] {
		t.Fatalf("routing/retries: %v %v %v", forms, accounts, ids)
	}
	f := forms[0]
	if f.Get("amount") != "1100" || f.Get("currency") != "eur" || f.Get("application_fee_amount") != "60" || f.Get("metadata[donation]") != "1" {
		t.Fatalf("form = %v", f)
	}
	if f.Get("metadata[tier_ref]") != "" || f.Get("metadata[user_ref]") == "" {
		t.Fatalf("entitlement metadata: %v", f)
	}
	settings["enabled"] = false
	if code, _ := post("/api/admin/donations", settings); code != 200 {
		t.Fatal(code)
	}
	if code, _ := post("/api/donations/intent", payment); code != 409 {
		t.Fatalf("disabled payment = %d", code)
	}
}

func TestTeamDonationPaymentIsolation(t *testing.T) {
	t.Setenv("LCHAT_DONATION_PAYMENT_ORIGIN", "https://payments.example")
	_, s := newTestServer(t)
	handler := s.handler()
	for _, path := range []string{"/donations/pay", "/static/donation-payment.js", "/static/donation-payment.css", "/", "/api/donations", "/static/shell.js", "/sw.js"} {
		req := httptest.NewRequest("GET", "https://payments.example"+path, nil)
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, req)
		want := 404
		if path == "/donations/pay" || path == "/static/donation-payment.js" || path == "/static/donation-payment.css" {
			want = 200
		}
		if w.Code != want {
			t.Fatalf("payment host %s = %d, want %d", path, w.Code, want)
		}
		if path == "/donations/pay" && (w.Header().Get("Cache-Control") != "no-store" || w.Header().Get("Referrer-Policy") != "no-referrer") {
			t.Fatal("payment capability must not be cached or sent as a referrer")
		}
	}
	req := httptest.NewRequest("GET", "https://chat.example/donations/pay", nil)
	w := httptest.NewRecorder()
	handler.ServeHTTP(w, req)
	if strings.Contains(w.Body.String(), "https://js.stripe.com/v3/") {
		t.Fatal("Stripe must never be served on the chat origin")
	}
	req = httptest.NewRequest("GET", "https://chat.example/api/donations?token=invalid", nil)
	w = httptest.NewRecorder()
	handler.ServeHTTP(w, req)
	if w.Code != 403 {
		t.Fatalf("anonymous config = %d", w.Code)
	}
}

func TestTeamDonationManagedAndUpstreamFailure(t *testing.T) {
	t.Setenv("LCHAT_DONATION_PAYMENT_ORIGIN", "https://payments.example")
	t.Setenv("LCHAT_STRIPE_MANAGED_PUBLISHABLE_KEY", "pk_test_managed")
	_, s := newTestServer(t)
	token := mintDeviceToken(t, s.db, "managed-donor")
	fail := false
	var captured url.Values
	stripe := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Stripe-Account") != "" {
			t.Error("managed charge must be made on the platform")
		}
		_ = r.ParseForm()
		captured = r.PostForm
		if fail {
			w.WriteHeader(400)
			_, _ = w.Write([]byte(`{"error":{"message":"private upstream detail"}}`))
			return
		}
		_, _ = w.Write([]byte(`{"client_secret":"pi_managed_secret_test"}`))
	}))
	defer stripe.Close()
	s.pay = &stripePlatform{db: s.db, key: "sk_test", apiBase: stripe.URL, client: stripe.Client()}
	if err := s.db.setConfig("stripe_express_account", "acct_managed_team"); err != nil {
		t.Fatal(err)
	}
	if err := s.db.setConfig("team_donations", `{"enabled":true,"currency":"usd","minimum_minor":100,"default_minor":1100}`); err != nil {
		t.Fatal(err)
	}
	call := func() *httptest.ResponseRecorder {
		body, _ := json.Marshal(map[string]any{"token": token, "amount_minor": 1100, "request_id": "managed-request-1234"})
		r := httptest.NewRequest("POST", "https://chat.example/api/donations/intent", bytes.NewReader(body))
		w := httptest.NewRecorder()
		s.handler().ServeHTTP(w, r)
		return w
	}
	w := call()
	if w.Code != 200 || captured.Get("transfer_data[destination]") != "acct_managed_team" || captured.Get("transfer_data[amount]") != "979" || captured.Get("application_fee_amount") != "" {
		t.Fatalf("managed split: %d %v", w.Code, captured)
	}
	fail = true
	w = call()
	if w.Code != 502 || strings.Contains(w.Body.String(), "private upstream detail") {
		t.Fatalf("upstream failure: %d %s", w.Code, w.Body.String())
	}
	t.Setenv("LCHAT_STRIPE_MANAGED_PUBLISHABLE_KEY", "")
	if w = call(); w.Code != 409 {
		t.Fatalf("missing publishable key: %d", w.Code)
	}
}
