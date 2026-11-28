package main

// 🤖 Service checks, the daily rollups the calm line draws, and the problems
// ("incidents") worked out from them.
//
// A check is one outside GET. It passes ("ok") when the process answers 200
// with its health body within slowMs; it is "slow" when it answers properly
// but later than that; anything else is "down" (no answer, a wrong status, a
// body that isn't the service's own). Probes are kept 100 days: the page
// shows 90, and the margin keeps a 90-day window whole across a late tick.

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"sort"
	"strings"
	"sync"
	"time"
)

type probeResult struct {
	Service string
	TS      time.Time
	State   string
	Ms      int
	Build   string
	Detail  string
}

// probeOne runs a single check. It never returns an error: a failure IS
// the result.
func probeOne(ctx context.Context, c *http.Client, s service, now time.Time) probeResult {
	r := probeResult{Service: s.Slug, TS: now}
	ctx, cancel := context.WithTimeout(ctx, probeTimeoutMs*time.Millisecond)
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, s.URL, nil)
	req.Header.Set("User-Agent", "eleven-status/"+buildVersion+" (+https://status.elevenmessenger.com)")
	start := time.Now()
	resp, err := c.Do(req)
	if err != nil {
		r.State, r.Ms, r.Detail = "down", probeTimeoutMs, "no answer"
		if ctx.Err() != nil {
			r.Detail = "no answer within 10 seconds"
		}
		return r
	}
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
	resp.Body.Close()
	r.Ms = int(time.Since(start).Milliseconds())
	if resp.StatusCode != http.StatusOK {
		r.State, r.Detail = "down", fmt.Sprintf("answered %d", resp.StatusCode)
		return r
	}
	build, ok := parseHealth(s.Kind, body)
	if !ok {
		r.State, r.Detail = "down", "answered, but not as itself"
		return r
	}
	r.Build = build
	if r.Ms > slowMs {
		r.State = "slow"
	} else {
		r.State = "ok"
	}
	return r
}

// parseHealth reads the build a healthy process reports. The two shapes are
// the platform contract's "ok <build>" and a space's /api/version JSON.
func parseHealth(kind string, body []byte) (string, bool) {
	switch kind {
	case "version":
		var v struct {
			Build string `json:"build"`
		}
		if json.Unmarshal(body, &v) != nil || v.Build == "" {
			return "", false
		}
		return clip(v.Build, 40), true
	default:
		s := strings.TrimSpace(string(body))
		if s != "ok" && !strings.HasPrefix(s, "ok ") {
			return "", false
		}
		return clip(strings.TrimSpace(strings.TrimPrefix(s, "ok")), 40), true
	}
}

func clip(s string, n int) string {
	if len(s) > n {
		return s[:n]
	}
	return s
}

// runProbes checks every service at once and stores the results.
func (s *Server) runProbes(ctx context.Context) error {
	now := s.now().UTC().Truncate(time.Second)
	var wg sync.WaitGroup
	res := make([]probeResult, len(s.services))
	for i, svc := range s.services {
		wg.Add(1)
		go func(i int, svc service) {
			defer wg.Done()
			res[i] = probeOne(ctx, s.client, svc, now)
		}(i, svc)
	}
	wg.Wait()
	tx, err := s.db.sql.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for _, r := range res {
		if _, err := tx.Exec(`INSERT OR REPLACE INTO probes(service,ts,state,ms,build,detail) VALUES(?,?,?,?,?,?)`,
			r.Service, r.TS.Unix(), r.State, r.Ms, r.Build, r.Detail); err != nil {
			return err
		}
	}
	if err := tx.Commit(); err != nil {
		return err
	}
	s.db.setTime("probes.last", now)
	return s.rebuildIncidents()
}

func (s *Server) pruneProbes() {
	cut := s.now().Add(-100 * 24 * time.Hour).Unix()
	_, _ = s.db.sql.Exec(`DELETE FROM probes WHERE ts < ?`, cut)
}

// ---- reading probes back -----------------------------------------------------

var severity = map[string]int{"ok": 0, "slow": 1, "down": 2}

type dayCell struct {
	Day   time.Time
	State string // ok | slow | down | nodata
}

// days returns one cell per UTC day, oldest first, ending today, with the
// worst state seen that day. service "" means every service together.
func (s *Server) days(service string, n int) []dayCell {
	today := s.now().UTC().Truncate(24 * time.Hour)
	from := today.AddDate(0, 0, -(n - 1))
	q := `SELECT ts/86400, MAX(CASE state WHEN 'down' THEN 2 WHEN 'slow' THEN 1 ELSE 0 END)
	      FROM probes WHERE ts >= ?` + svcFilter(service) + ` GROUP BY ts/86400`
	args := []any{from.Unix()}
	if service != "" {
		args = append(args, service)
	}
	worst := map[int64]int{}
	rows, err := s.db.sql.Query(q, args...)
	if err == nil {
		for rows.Next() {
			var d int64
			var w int
			if rows.Scan(&d, &w) == nil {
				worst[d] = w
			}
		}
		rows.Close()
	}
	names := []string{"ok", "slow", "down"}
	out := make([]dayCell, n)
	for i := 0; i < n; i++ {
		d := from.AddDate(0, 0, i)
		c := dayCell{Day: d, State: "nodata"}
		if w, ok := worst[d.Unix()/86400]; ok {
			c.State = names[w]
		}
		out[i] = c
	}
	return out
}

func svcFilter(service string) string {
	if service == "" {
		return ""
	}
	return " AND service = ?"
}

// passRate is the share of checks that passed since `since`, or -1 with no
// checks at all.
func (s *Server) passRate(service string, since time.Time) float64 {
	args := []any{since.Unix()}
	if service != "" {
		args = append(args, service)
	}
	var total, ok int
	_ = s.db.sql.QueryRow(`SELECT COUNT(*), COALESCE(SUM(state='ok'),0) FROM probes WHERE ts >= ?`+svcFilter(service), args...).Scan(&total, &ok)
	if total == 0 {
		return -1
	}
	return float64(ok) / float64(total)
}

func (s *Server) latest(service string) (probeResult, bool) {
	var r probeResult
	var ts int64
	err := s.db.sql.QueryRow(`SELECT service, ts, state, ms, build, detail FROM probes WHERE service=? ORDER BY ts DESC LIMIT 1`, service).
		Scan(&r.Service, &ts, &r.State, &r.Ms, &r.Build, &r.Detail)
	if err != nil {
		return r, false
	}
	r.TS = time.Unix(ts, 0).UTC()
	return r, true
}

func (s *Server) recent(service string, n int) []probeResult {
	rows, err := s.db.sql.Query(`SELECT ts, state, ms, build, detail FROM probes WHERE service=? ORDER BY ts DESC LIMIT ?`, service, n)
	if err != nil {
		return nil
	}
	defer rows.Close()
	var out []probeResult
	for rows.Next() {
		r := probeResult{Service: service}
		var ts int64
		if rows.Scan(&ts, &r.State, &r.Ms, &r.Build, &r.Detail) == nil {
			r.TS = time.Unix(ts, 0).UTC()
			out = append(out, r)
		}
	}
	return out
}

// medianMs is the median response of answered checks since `since`; -1 when
// there are none.
func (s *Server) medianMs(service string, since time.Time) int {
	rows, err := s.db.sql.Query(`SELECT ms FROM probes WHERE service=? AND ts >= ? AND state != 'down' ORDER BY ms`, service, since.Unix())
	if err != nil {
		return -1
	}
	defer rows.Close()
	var ms []int
	for rows.Next() {
		var m int
		if rows.Scan(&m) == nil {
			ms = append(ms, m)
		}
	}
	if len(ms) == 0 {
		return -1
	}
	return ms[len(ms)/2]
}

// buildSince is when the service first reported the build it reports now.
func (s *Server) buildSince(service, build string) time.Time {
	if build == "" {
		return time.Time{}
	}
	// The newest check that reported something else bounds the run of this
	// build; the first check after it is when this build appeared.
	var before int64
	_ = s.db.sql.QueryRow(`SELECT COALESCE(MAX(ts),0) FROM probes WHERE service=? AND build != ? AND build != ''`, service, build).Scan(&before)
	var first int64
	_ = s.db.sql.QueryRow(`SELECT COALESCE(MIN(ts),0) FROM probes WHERE service=? AND build = ? AND ts > ?`, service, build, before).Scan(&first)
	if first == 0 {
		return time.Time{}
	}
	return time.Unix(first, 0).UTC()
}

// ---- incidents ------------------------------------------------------------------

type timelineItem struct {
	TS   int64  `json:"ts"`
	Text string `json:"text"`
	Hand bool   `json:"hand,omitempty"` // a person wrote it (incidents/*.json)
}

type incident struct {
	ID       string
	Service  string
	Started  time.Time
	Ended    time.Time // zero while still going
	Worst    string
	PeakMs   int
	Timeline []timelineItem
	Note     *incidentNote
}

func (i incident) Open() bool { return i.Ended.IsZero() }

// deriveIncidents works problems out of one service's checks, oldest first.
// A problem opens at the first of two checks in a row that did not pass (one
// lone blip shows on the calm line but is not a problem), and closes at the
// first of two passing checks in a row.
func deriveIncidents(service string, checks []probeResult) []incident {
	var out []incident
	var cur *incident
	okRun := 0
	for i, c := range checks {
		bad := c.State != "ok"
		if cur == nil {
			if bad && i+1 < len(checks) && checks[i+1].State != "ok" {
				cur = &incident{Service: service, Started: c.TS, Worst: c.State, PeakMs: c.Ms}
				cur.ID = fmt.Sprintf("%s-%d", service, c.TS.Unix())
				cur.Timeline = append(cur.Timeline, timelineItem{TS: c.TS.Unix(), Text: startText(c)})
			}
			continue
		}
		if bad {
			okRun = 0
			if c.Ms > cur.PeakMs {
				cur.PeakMs = c.Ms
			}
			if severity[c.State] > severity[cur.Worst] {
				cur.Worst = c.State
				cur.Timeline = append(cur.Timeline, timelineItem{TS: c.TS.Unix(), Text: startText(c)})
			}
			continue
		}
		okRun++
		if okRun == 1 {
			cur.Ended = c.TS // provisional: the first pass of the run
		}
		if okRun == 2 {
			cur.Timeline = append(cur.Timeline, timelineItem{TS: cur.Ended.Unix(), Text: "Checks passed again."})
			out = append(out, *cur)
			cur, okRun = nil, 0
		}
	}
	if cur != nil {
		cur.Ended = time.Time{} // one passing check is not an end yet
		out = append(out, *cur)
	}
	return out
}

func startText(c probeResult) string {
	if c.State == "slow" {
		return "Checks started taking longer than 2 seconds."
	}
	switch c.Detail {
	case "no answer within 10 seconds":
		return "Checks stopped getting an answer within 10 seconds."
	case "no answer":
		return "Checks could not reach the service."
	case "":
		return "Checks started failing."
	}
	return "Checks started failing: the service " + c.Detail + "."
}

// rebuildIncidents rewrites the incidents table from the kept probes.
func (s *Server) rebuildIncidents() error {
	var all []incident
	for _, svc := range s.services {
		rows, err := s.db.sql.Query(`SELECT ts, state, ms, detail FROM probes WHERE service=? ORDER BY ts`, svc.Slug)
		if err != nil {
			return err
		}
		var checks []probeResult
		for rows.Next() {
			var c probeResult
			var ts int64
			if rows.Scan(&ts, &c.State, &c.Ms, &c.Detail) == nil {
				c.TS = time.Unix(ts, 0).UTC()
				checks = append(checks, c)
			}
		}
		rows.Close()
		all = append(all, deriveIncidents(svc.Slug, checks)...)
	}
	tx, err := s.db.sql.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.Exec(`DELETE FROM incidents`); err != nil {
		return err
	}
	for _, in := range all {
		tl, _ := json.Marshal(in.Timeline)
		var ended int64
		if !in.Ended.IsZero() {
			ended = in.Ended.Unix()
		}
		if _, err := tx.Exec(`INSERT INTO incidents(id,service,started,ended,worst,peak_ms,timeline) VALUES(?,?,?,?,?,?,?)`,
			in.ID, in.Service, in.Started.Unix(), ended, in.Worst, in.PeakMs, string(tl)); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// incidents reads problems newest first; service "" = all; since = start bound.
func (s *Server) incidents(service string, since time.Time) []incident {
	args := []any{since.Unix()}
	if service != "" {
		args = append(args, service)
	}
	rows, err := s.db.sql.Query(`SELECT id, service, started, ended, worst, peak_ms, timeline FROM incidents WHERE started >= ?`+svcFilter(service)+` ORDER BY started DESC`, args...)
	if err != nil {
		return nil
	}
	defer rows.Close()
	var out []incident
	for rows.Next() {
		var in incident
		var st, en int64
		var tl string
		if rows.Scan(&in.ID, &in.Service, &st, &en, &in.Worst, &in.PeakMs, &tl) != nil {
			continue
		}
		in.Started = time.Unix(st, 0).UTC()
		if en != 0 {
			in.Ended = time.Unix(en, 0).UTC()
		}
		_ = json.Unmarshal([]byte(tl), &in.Timeline)
		if n := s.notes.match(in); n != nil {
			in.Note = n
			for _, u := range n.Updates {
				in.Timeline = append(in.Timeline, timelineItem{TS: u.At.Unix(), Text: u.Text, Hand: true})
			}
			sort.SliceStable(in.Timeline, func(a, b int) bool { return in.Timeline[a].TS < in.Timeline[b].TS })
		}
		out = append(out, in)
	}
	return out
}
