package admin

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"lchat/internal/cloudreport"
	"lchat/internal/tokens"
)

// testReport is a small business, with one of everything the pages mention.
func testReport(now time.Time) cloudreport.Report {
	at := func(days int) int64 { return now.AddDate(0, 0, days).Unix() }
	return cloudreport.Report{At: now.Unix(), Costs: cloudreport.Costs{HostingEURMonth: 40, AIEURThisMonth: 2.5},
		Spaces: []cloudreport.Space{
			{Host: "x7k2.example", Name: "Harbour <Studio>", CreatedAt: at(0), Plan: "paid", PlanName: "Team", People: 1200, Storage: 3 << 30,
				StorageCap: 10 << 30, SetUp: true, ReportedAt: at(0), NetEURYear: 1200, PaidUntil: at(20), PaymentFailedAt: at(-2)},
			{Host: "p9mq.example", Name: "Field Notes", CreatedAt: at(-200), Plan: "paid", PlanName: "Community", People: 40, Storage: 95 << 20,
				StorageCap: 100 << 20, SetUp: true, ReportedAt: at(-1), NetEURYear: 60, PaidUntil: at(9), Cancelling: true},
			{Host: "m5yz.example", CreatedAt: at(-400), Plan: "free", People: 1, Storage: 900, SetUp: true}, // sealed name, never reported
			{Host: "empty.example", CreatedAt: at(-3), Plan: "free"},
			{Host: "demo.example", CreatedAt: at(-1), Plan: "demo", SetUp: true, People: 3},
		},
		Days: []cloudreport.Day{
			{Day: now.UTC().AddDate(0, 0, -32).Format(time.DateOnly), Totals: cloudreport.Totals{People: 1158, NetEURMonth: 110}},
			{Day: now.UTC().Format(time.DateOnly), Totals: cloudreport.Totals{People: 1241}},
		}}
}

func testCloud(t *testing.T) *httptest.Server {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != cloudreport.Path || tokens.Bearer(r) != "report-tok" {
			http.Error(w, "no", http.StatusUnauthorized)
			return
		}
		_ = json.NewEncoder(w).Encode(testReport(time.Now()))
	}))
	t.Cleanup(ts.Close)
	return ts
}

func TestPages(t *testing.T) {
	ts, s, key := testAdmin(t)
	d := newDevice(t, ts, s)
	d.setUp(linkCode(t, key, s.origin, linkClaims{Email: "sam@example.com"}))
	for path, want := range map[string][]string{
		"/overview": {"1,241", "83 more than a month ago", "€105", "€5 less than a month ago", "1 new this month", "1 on the free plan",
			"Harbour &lt;Studio&gt;: payment failed", "Field Notes: nearly out of storage", "95 MB of 100 MB", "Field Notes: cancelling"},
		"/teams": {`href="/teams/x7k2.example"`, "Harbour &lt;Studio&gt;", ">m5yz.example</a></th>", "3 teams", "Never",
			"Not listed: 1 space nobody finished setting up and 1 demo."},
		"/teams/x7k2.example": {`href="/teams" rel="up"`, "1,200", "Of 10 GB", "€100 a month", "hasn’t gone through since"},
		"/business":           {"€105", "€43", "€63", "€2.50 so far this month", "The next ends"},
	} {
		res, body := d.get(path)
		if res.StatusCode != http.StatusOK {
			t.Errorf("%s: %d", path, res.StatusCode)
		}
		for _, w := range want {
			if !strings.Contains(body, w) {
				t.Errorf("%s doesn't say %q", path, w)
			}
		}
		if strings.Contains(body, "Harbour <Studio>") || strings.Contains(body, "empty.example") {
			t.Errorf("%s: an unescaped name, or a space nobody set up", path)
		}
		if res, _ := newDevice(t, ts, s).get(path); res.StatusCode != http.StatusSeeOther {
			t.Errorf("%s opened for a stranger: %d", path, res.StatusCode)
		}
	}
	if res, body := d.get("/teams/nobody.example"); res.StatusCode != http.StatusNotFound || !strings.Contains(body, "no team at this address") {
		t.Errorf("a team that isn't there: %d", res.StatusCode)
	}
}

// With cloud down, a page shows the last figures and says so; with none ever
// fetched, it says that instead of showing zeros.
func TestCloudDown(t *testing.T) {
	ts, s, key := testAdmin(t)
	d := newDevice(t, ts, s)
	d.setUp(linkCode(t, key, s.origin, linkClaims{Email: "sam@example.com"}))
	good := s.source.url
	s.source.url = good + "/gone"
	if res, body := d.get("/teams"); res.StatusCode != http.StatusBadGateway || !strings.Contains(body, "Couldn’t get the figures") {
		t.Fatalf("no figures yet: %d", res.StatusCode)
	}
	s.source.url = good
	if _, body := d.get("/teams"); strings.Contains(body, "Couldn’t get") {
		t.Fatal("cloud is back")
	}
	s.source.url = good + "/gone"
	if _, body := d.get("/teams"); strings.Contains(body, "Couldn’t get") {
		t.Fatal("a fresh answer is reused, not fetched again")
	}
	s.now = func() time.Time { return time.Now().Add(2 * reportFresh) }
	if res, body := d.get("/teams"); res.StatusCode != http.StatusOK || !strings.Contains(body, "These are from") || !strings.Contains(body, "Field Notes") {
		t.Fatalf("the last figures, and their age: %d", res.StatusCode)
	}
}

func TestFormat(t *testing.T) {
	now := time.Date(2026, 12, 22, 9, 0, 0, 0, time.UTC)
	for _, c := range [][2]string{
		{num(0), "0"}, {num(999), "999"}, {num(1264), "1,264"}, {num(1234567), "1,234,567"}, {num(-1264), "-1,264"}, {num(-126), "-126"},
		{count(1, "team", "teams"), "1 team"}, {count(2723, "team", "teams"), "2,723 teams"},
		{euro(0), "€0"}, {euro(2.5), "€2.50"}, {euro(1310.4), "€1,310"}, {euro(-30), "−€30"}, {euro(9.999), "€10"}, {euro(-0.001), "€0"},
		{size(0), "0 bytes"}, {size(900), "900 bytes"}, {size(95 << 20), "95 MB"}, {size(10 << 30), "10 GB"}, {size(3328599654), "3.1 GB"}, {size(1020 << 20), "1 GB"},
		{date(now.Unix(), now), "22 December"}, {date(now.AddDate(-1, 0, 0).Unix(), now), "22 December 2025"},
		{ago(0, now), "Never"}, {ago(now.Add(-8*time.Hour).Unix(), now), "Today"}, {ago(now.Add(-10*time.Hour).Unix(), now), "Yesterday"}, {ago(now.AddDate(0, 0, -6).Unix(), now), "6 days ago"},
		{change(5, 5, euro), "Same as a month ago"}, {change(5, 8, euro), "€3 less than a month ago"},
	} {
		if c[0] != c[1] {
			t.Errorf("got %q, want %q", c[0], c[1])
		}
	}
}

func TestWeeksAndMonthAgo(t *testing.T) {
	now := time.Date(2026, 12, 22, 9, 0, 0, 0, time.UTC) // a Tuesday
	days := []cloudreport.Day{
		{Day: "2026-09-01", Totals: cloudreport.Totals{People: 1}}, // too old for either
		{Day: "2026-11-19", Totals: cloudreport.Totals{People: 5}},
		{Day: "2026-12-14", Totals: cloudreport.Totals{People: 6}},
		{Day: "2026-12-20", Totals: cloudreport.Totals{People: 7}}, // Sunday: same week, later
		{Day: "2026-12-21", Totals: cloudreport.Totals{People: 9}},
	}
	got := weeks(days, now)
	if len(got) != 3 || got[0] != (week{6, "16 Nov", 5}) || got[1] != (week{10, "14 Dec", 7}) || got[2] != (week{11, "21 Dec", 9}) {
		t.Errorf("weeks: %+v", got)
	}
	if d, ok := monthAgo(days, now); !ok || d.People != 5 {
		t.Errorf("a month ago: %+v %v", d, ok)
	}
	if _, ok := monthAgo(days[:1], now); ok {
		t.Error("September isn't a month ago")
	}
	sunday := time.Date(2026, 12, 20, 23, 0, 0, 0, time.UTC)
	if got := weeks(days, sunday); got[len(got)-1].Start != "14 Dec" {
		t.Errorf("a Sunday belongs to the week before Monday: %+v", got)
	}
}
