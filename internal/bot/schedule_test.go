package bot

import (
	"strings"
	"testing"
	"time"
)

func mustValidate(t *testing.T, r *Recipe) {
	t.Helper()
	if err := r.validate(); err != nil {
		t.Fatalf("validate: %v", err)
	}
}

func TestScheduleRuleValidation(t *testing.T) {
	// The two valid shapes: a daily wall-clock alarm, and an interval.
	mustValidate(t, &Recipe{Rules: []Rule{
		{On: "schedule", At: "09:00", TZ: "Europe/Dublin", Repeat: "daily", Action: "reply", Text: "morning"},
	}})
	mustValidate(t, &Recipe{Rules: []Rule{
		{On: "schedule", Every: "2h", Action: "reply", Text: "tick"},
	}})

	bad := []struct {
		name string
		rule Rule
		want string
	}{
		{"both at and every", Rule{On: "schedule", At: "09:00", Every: "1h", Action: "reply", Text: "x"}, "exactly one"},
		{"neither at nor every", Rule{On: "schedule", Action: "reply", Text: "x"}, "exactly one"},
		{"bad at", Rule{On: "schedule", At: "25:00", Action: "reply", Text: "x"}, "bad at"},
		{"bad tz", Rule{On: "schedule", At: "09:00", TZ: "Mars/Olympus", Action: "reply", Text: "x"}, "bad tz"},
		{"bad repeat", Rule{On: "schedule", At: "09:00", Repeat: "hourly", Action: "reply", Text: "x"}, "unknown repeat"},
		{"tz on interval", Rule{On: "schedule", Every: "1h", TZ: "UTC", Action: "reply", Text: "x"}, "belong to at-schedules"},
		{"no text", Rule{On: "schedule", Every: "1h", Action: "reply"}, "needs text"},
		{"unknown action", Rule{On: "schedule", Every: "1h", Action: "announce"}, "unknown schedule action"},
		{"message filter", Rule{On: "schedule", Every: "1h", Action: "reply", Text: "x", Keyword: "hi"}, "no message filters"},
		{"at on message rule", Rule{On: "message", Action: "commands", At: "09:00"}, "belong to schedule rules"},
	}
	for _, tc := range bad {
		err := (&Recipe{Rules: []Rule{tc.rule}}).validate()
		if err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("%s: want error containing %q, got %v", tc.name, tc.want, err)
		}
	}
}

func TestNextOccurrence(t *testing.T) {
	dublin, _ := time.LoadLocation("Europe/Dublin")
	daily := &Rule{On: "schedule", At: "09:00", TZ: "Europe/Dublin", Action: "reply", Text: "x", loc: dublin}

	// Before today's 09:00 → today at 09:00 Dublin time.
	now := time.Date(2026, 7, 7, 6, 30, 0, 0, time.UTC) // 07:30 Dublin (IST)
	next := nextOccurrence(daily, now)
	if got := next.In(dublin).Format("2006-01-02 15:04"); got != "2026-07-07 09:00" {
		t.Errorf("before: got %s", got)
	}

	// After today's 09:00 → tomorrow.
	now = time.Date(2026, 7, 7, 9, 30, 0, 0, dublin)
	next = nextOccurrence(daily, now)
	if got := next.In(dublin).Format("2006-01-02 15:04"); got != "2026-07-08 09:00" {
		t.Errorf("after: got %s", got)
	}

	// Exactly at 09:00 → strictly after now, so tomorrow.
	now = time.Date(2026, 7, 7, 9, 0, 0, 0, dublin)
	if next := nextOccurrence(daily, now); !next.After(now) {
		t.Errorf("at: next %v not after now", next)
	}

	// Interval mode.
	interval := &Rule{On: "schedule", Every: "90m", Action: "reply", Text: "x", every: 90 * time.Minute}
	now = time.Date(2026, 7, 7, 12, 0, 0, 0, time.UTC)
	if next := nextOccurrence(interval, now); !next.Equal(now.Add(90 * time.Minute)) {
		t.Errorf("interval: got %v", next)
	}
}
