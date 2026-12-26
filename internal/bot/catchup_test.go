package bot

import (
	"fmt"
	"regexp"
	"slices"
	"testing"
	"time"
)

func catchUpRuntime(kinds map[string]string) *Runtime {
	r := &Runtime{Session: &Session{Name: "Eleven"}, cursors: map[string]int64{}, keys: map[string]threadEntry{},
		agents: map[string]bool{"Deploys": true}, mention: regexp.MustCompile(`(?i)@Eleven\b`), bare: regexp.MustCompile(`(?i)Eleven\b`)}
	for id, kind := range kinds {
		r.keys[id] = threadEntry{kind: kind}
	}
	return r
}

func missedAt(id int64, at time.Time, name, text string) missedMsg {
	return missedMsg{received: received{id: id, at: at, late: true}, chatPayload: chatPayload{Name: name, Text: text}}
}

func ids(chosen map[int64]bool) (out []int64) {
	for id := range chosen {
		out = append(out, id)
	}
	slices.Sort(out)
	return out
}

func TestToAnswer(t *testing.T) {
	now := time.Unix(1_800_000_000, 0)
	r := catchUpRuntime(map[string]string{"dm": "dm", "group": "group"})
	r.cursors["dm"] = 10
	mine := missedAt(16, now, "Eleven", "Answer")
	mine.Answers = 12
	app := missedAt(17, now, "Ann", "")
	app.Type = "todo.add"
	gaps := map[string][]missedMsg{
		"dm": {
			missedAt(10, now, "Ann", "dealt with"),
			missedAt(11, now.Add(-catchUpAge-time.Second), "Ann", "old"),
			missedAt(12, now, "Ann", "answered, though that wasn't noted"),
			missedAt(13, now.Add(-catchUpAge+time.Second), "Ann", "still in time"),
			missedAt(14, now, "Deploys", "another bot"),
			missedAt(15, now, "", ""), // unsent, or it can't be read
			mine, app,
		},
		"group": {
			missedAt(21, now, "Ann", "not for the bot"),
			missedAt(22, now, "Ann", "@Eleven hi"),
			missedAt(23, now, "Ann", "Eleven is great"), // only counts when it listens for its name
		},
	}
	if got := ids(r.toAnswer(gaps, now)); !slices.Equal(got, []int64{13, 22}) {
		t.Errorf("chose %v", got)
	}
	r.listen, r.ai = "name", &anthropicClient{}
	if got := ids(r.toAnswer(gaps, now)); !slices.Equal(got, []int64{13, 22, 23}) {
		t.Errorf("listening for its name, chose %v", got)
	}
	// One that watches everything catches up on everything, within the same limits.
	r.Watches = true
	if got := ids(r.toAnswer(gaps, now)); !slices.Equal(got, []int64{13, 21, 22, 23}) {
		t.Errorf("watching, chose %v", got)
	}
}

func TestToAnswerLimits(t *testing.T) {
	now := time.Now()
	kinds, gaps := map[string]string{}, map[string][]missedMsg{}
	var id int64
	for i := range 6 {
		thread := fmt.Sprint("dm", i)
		kinds[thread] = "dm"
		for range 5 {
			id++
			gaps[thread] = append(gaps[thread], missedAt(id, now, "Ann", "hi"))
		}
	}
	// The newest three in each, until there are ten.
	if got := ids(catchUpRuntime(kinds).toAnswer(gaps, now)); !slices.Equal(got, []int64{15, 18, 19, 20, 23, 24, 25, 28, 29, 30}) {
		t.Errorf("chose %v", got)
	}
}

// Work a page asked for isn't done late: it may have been done already.
func TestCatchLeavesServiceWorkAfterARestart(t *testing.T) {
	r := catchUpRuntime(map[string]string{"dm": "dm"})
	m := missedAt(5, time.Now(), "Ann", "")
	m.Type = "connect.op"
	if !r.catch("dm", m, false, true) || r.cursors["dm"] != 5 {
		t.Errorf("it should be passed over: at %d", r.cursors["dm"])
	}
}

func TestStartAt(t *testing.T) {
	recent, old := time.Now().Unix(), time.Now().Add(-24*time.Hour).Unix()
	for _, c := range []struct {
		name     string
		resuming bool
		saved    map[string]int64
		created  int64
		want     int64
	}{
		{"nothing was ever saved", true, nil, recent, 50},
		{"where it left off", true, map[string]int64{"t": 40}, old, 40},
		{"started while it was away", true, map[string]int64{}, recent, 0},
		{"added to while it was away", true, map[string]int64{}, old, 50},
		{"added to just now", false, map[string]int64{"t": 40}, recent, 50},
	} {
		r := &Runtime{resuming: c.resuming, saved: c.saved}
		if got := r.startAt("t", c.created, 50); got != c.want {
			t.Errorf("%s: %d, want %d", c.name, got, c.want)
		}
	}
}

func TestAsOf(t *testing.T) {
	hist := []HistoryMsg{
		{ID: 1, Text: "one"}, {ID: 2, Text: "two"}, {ID: 3, Text: "three"},
		{ID: 4, Text: "to one", Mine: true, Answers: 1}, {ID: 5, Text: "to two", Mine: true, Answers: 2}, {ID: 6, Text: "four"},
	}
	for id, want := range map[int64][]string{
		2: {"one", "to one", "two"},
		3: {"one", "to one", "two", "to two", "three"},
	} {
		var got []string
		for _, m := range asOf(slices.Clone(hist), id) {
			got = append(got, m.Text)
		}
		if !slices.Equal(got, want) {
			t.Errorf("as of %d: %q, want %q", id, got, want)
		}
	}
}
