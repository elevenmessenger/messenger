package cloud

import (
	"testing"
	"time"

	"lchat/internal/cloudreport"
	"lchat/internal/controlapi"
)

// A meter sweep writes today's row; a later one the same day replaces it, a
// new day adds one, and the report carries only the recent ones.
func TestDailyTotals(t *testing.T) {
	_, s, _ := billingTestCloud(t)
	id := insertSpaceRow(t, s.db, "a.example.com", 5)
	insertSpaceRow(t, s.db, "never-set-up.example.com", 6)
	people := func(n int) {
		t.Helper()
		if err := s.db.recordSpaceReport(id, controlapi.Stats{Members: n, People: n, SetupComplete: true}, time.Now().Unix()); err != nil {
			t.Fatal(err)
		}
	}
	people(3)
	s.meterOnce()
	day := time.Now().UTC()
	if got, err := s.db.dailyTotals(day.AddDate(0, 0, -2)); err != nil || len(got) != 1 || got[0].Teams != 1 || got[0].People != 3 {
		t.Fatalf("after a sweep: %+v %v", got, err)
	}
	people(8)
	s.recordDailyTotals(day)
	s.recordDailyTotals(day.AddDate(0, 0, -1))
	s.recordDailyTotals(day.AddDate(0, 0, -reportDays-1))
	rep, err := s.report(day)
	if err != nil {
		t.Fatal(err)
	}
	if len(rep.Days) != 2 || rep.Days[1].Day != day.Format(time.DateOnly) || rep.Days[1].People != 8 {
		t.Fatalf("want yesterday then today, and nothing older: %+v", rep.Days)
	}
}

func TestTotal(t *testing.T) {
	got := cloudreport.Total([]cloudreport.Space{
		{Plan: "free", SetUp: true, People: 4},
		{Plan: "free", People: 1},              // never set up
		{Plan: "demo", SetUp: true, People: 9}, // a demo
		{Plan: "paid", SetUp: true, People: 10, NetEURYear: 120},
		{Plan: "paid", NetEURYear: 60}, // paid for, not set up yet
	})
	if want := (cloudreport.Totals{Teams: 3, People: 14, Paying: 2, NetEURMonth: 15}); got != want {
		t.Fatalf("got %+v, want %+v", got, want)
	}
}
