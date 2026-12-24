package cloud

import (
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"

	"lchat/internal/cloudreport"
	"lchat/internal/controlapi"
	"lchat/internal/stripe"
	"lchat/internal/tokens"
)

// The admin's view: a paid space with its own report, a free one the meter
// last read, and nothing that says who either belongs to.
func TestReport(t *testing.T) {
	srv, s, _ := billingTestCloud(t)
	s.reportHash = tokens.Hash("report-tok")
	s.billing.tiers[0].NetEURYear = 60
	s.storageCaps = map[string]int64{"free": 1000, "family": 5000}
	s.pool.costs = defaultPoolCosts()
	tok := mintCaller(t, srv, "home")
	paid, _ := decodeBody(t, createSpace(t, srv, tok, "owner-account-1"))["host"].(string)
	free := insertSpaceRow(t, s.db, "free.example.com", 5)
	if err := s.db.setStorageBytes(free, 77, true, 4, 9); err != nil {
		t.Fatal(err)
	}
	if err := s.db.recordSpaceReport(1, controlapi.Stats{Members: 3, People: 2, SetupComplete: true, StorageBytes: 900, Name: "Harbour"}, 42); err != nil {
		t.Fatal(err)
	}
	deliver := func(event string) {
		t.Helper()
		payload := []byte(event)
		if r := postWebhook(t, srv, payload, stripe.SignatureHeader(payload, "whsec_test_secret", time.Now())); r.StatusCode != http.StatusOK {
			t.Fatalf("webhook: %d", r.StatusCode)
		}
	}
	status := func(st string) {
		deliver(`{"type":"customer.subscription.updated","data":{"object":{"id":"sub_9","status":"` + st + `",
			"metadata":{"space_id":"1"},"current_period_end":1900000000}}}`)
	}
	deliver(`{"type":"checkout.session.completed","data":{"object":{"mode":"subscription","client_reference_id":"1",
		"customer":"cus_secret","subscription":"sub_9","metadata":{"tier":"family"}}}}`)
	status("past_due")

	get := func() (cloudreport.Report, string) {
		t.Helper()
		code, body := getReport(t, srv.URL, "report-tok")
		var rep cloudreport.Report
		if err := json.Unmarshal([]byte(body), &rep); code != http.StatusOK || err != nil {
			t.Fatalf("report: %d %v", code, err)
		}
		return rep, body
	}
	rep, body := get()
	if len(rep.Spaces) != 2 || rep.Spaces[0].Host != paid {
		t.Fatalf("want both spaces, newest first: %+v", rep.Spaces)
	}
	p, f := rep.Spaces[0], rep.Spaces[1]
	if p.Plan != "paid" || p.PlanName != "Family" || p.Name != "Harbour" || p.People != 2 || p.Storage != 900 || p.StorageCap != 5000 ||
		p.ReportedAt != 42 || !p.SetUp || p.NetEURYear != 60 || p.PaidUntil != 1900000000 || p.PaymentFailedAt == 0 {
		t.Errorf("paid space: %+v", p)
	}
	if f.Plan != "free" || f.People != 4 || f.Storage != 77 || f.StorageCap != 1000 || f.ReportedAt != 0 || !f.SetUp || f.NetEURYear != 0 {
		t.Errorf("free space: %+v", f)
	}
	if rep.Costs.HostingEURMonth <= 0 {
		t.Errorf("hosting estimate missing: %+v", rep.Costs)
	}
	for _, secret := range []string{"owner-account-1", "cus_secret", "sub_9", "requester", "caller"} {
		if strings.Contains(body, secret) {
			t.Errorf("the report must not carry %q", secret)
		}
	}

	// A report without a name (the space sealed it) takes the name back.
	if err := s.db.recordSpaceReport(1, controlapi.Stats{Members: 3, People: 2}, 43); err != nil {
		t.Fatal(err)
	}
	if rep, _ := get(); rep.Spaces[0].Name != "" {
		t.Errorf("a sealed name is still shown: %+v", rep.Spaces[0])
	}

	// Stripe repeats past_due on every retry: the first one's time stands.
	if _, err := s.db.sql.Exec(`UPDATE spaces SET payment_failed_at = 7 WHERE id = 1`); err != nil {
		t.Fatal(err)
	}
	status("past_due")
	if rep, _ := get(); rep.Spaces[0].PaymentFailedAt != 7 {
		t.Errorf("a retry moved the start of the failure: %+v", rep.Spaces[0])
	}
	status("active")
	if rep, _ := get(); rep.Spaces[0].PaymentFailedAt != 0 {
		t.Errorf("paid again, still marked failed: %+v", rep.Spaces[0])
	}
}

// The report's token opens the report and nothing else, no other token opens
// the report, and with none configured it is shut.
func TestReportToken(t *testing.T) {
	srv, s := newTestServer(t, okControl(t))
	if code, _ := getReport(t, srv.URL, ""); code != http.StatusUnauthorized {
		t.Errorf("unconfigured: %d", code)
	}
	s.reportHash = tokens.Hash("report-tok")
	for _, bad := range []string{"", "wrong", mintCaller(t, srv, "home")} {
		if code, _ := getReport(t, srv.URL, bad); code != http.StatusUnauthorized {
			t.Errorf("token %q: %d", bad, code)
		}
	}
	for _, path := range []string{"/api/admin/tokens", "/api/pool", "/api/instances?requester=x"} {
		req, _ := http.NewRequest("GET", srv.URL+path, nil)
		req.Header.Set("Authorization", "Bearer report-tok")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.StatusCode != http.StatusUnauthorized {
			t.Errorf("the report token opened %s: %d", path, resp.StatusCode)
		}
	}
}

func getReport(t *testing.T, base, token string) (int, string) {
	t.Helper()
	req, _ := http.NewRequest("GET", base+cloudreport.Path, nil)
	req.Header.Set("Authorization", "Bearer "+token)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	return resp.StatusCode, string(b)
}
