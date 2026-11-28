package main

// 🤖 Rebuilding the three public ledgers from what the app holds.
//
// Access ledger. One list of every hands-on change to production (Paul's
// call, 2026-11-28: platform activity and shell sessions together, with a
// filter). Today its rows come from:
//   - elevenbox's shell sessions, as its collector last published them
//     (archive ssh-sessions.json), each joined to its why-entry the way the
//     old page joined them: same operator, same UTC date, the overlapping or
//     nearest "HH:MM–HH:MM" window;
//   - the hand-written why-entries (archive ssh-entries.json plus the
//     committed web/status/ssh/*.json). An entry that matches no collected
//     session becomes a row of its own: kepler's shell sessions and the dev
//     boxes are recorded this way, because nothing collects them yet.
// Carloku's console and CLI Activity joins when the platform offers an
// export (filed on carlos/platform); until then it cannot be read.
//
// Prompt ledger. The frozen registry corpus (archive prompts/<slug>/...),
// plus sessions read from Amadan's ledger as they accrue (amadan.go).
//
// Carbon. The frozen built entries from the committed carbon.json; the gap
// estimate and the Amadan-counted half are worked out at read time
// (carbon.go).

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io/fs"
	"log"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
)

// ---- incident notes ---------------------------------------------------------------

type noteUpdate struct {
	At   time.Time `json:"at"`
	Text string    `json:"text"`
}

type incidentNote struct {
	Service string       `json:"service"`
	Started time.Time    `json:"started"`
	Summary string       `json:"summary"`
	Updates []noteUpdate `json:"updates"`
}

type noteSet []incidentNote

func loadNotes(fsys fs.FS) noteSet {
	var out noteSet
	paths, _ := fs.Glob(fsys, "incidents/*.json")
	for _, p := range paths {
		b, err := fs.ReadFile(fsys, p)
		if err != nil {
			continue
		}
		var n incidentNote
		if err := json.Unmarshal(b, &n); err != nil || n.Service == "" || n.Started.IsZero() {
			log.Printf("status: %s: not a usable incident note (%v)", p, err)
			continue
		}
		out = append(out, n)
	}
	return out
}

// match finds the note for a problem: same service, started within two
// hours either side, nearest wins.
func (ns noteSet) match(in incident) *incidentNote {
	var best *incidentNote
	bestD := 2 * time.Hour
	for i := range ns {
		if ns[i].Service != in.Service {
			continue
		}
		d := ns[i].Started.Sub(in.Started)
		if d < 0 {
			d = -d
		}
		if d <= bestD {
			best, bestD = &ns[i], d
		}
	}
	return best
}

// ---- access ledger ------------------------------------------------------------------

type sshSession struct {
	ID          string `json:"id"`
	Operator    string `json:"operator"`
	Start       string `json:"start"`
	End         string `json:"end"`
	Connections int    `json:"connections"`
	Source      string `json:"source"`
}

// whyEntry is one hand-written entry (web/status/ssh/README.md). The fields
// after refs are optional and newer: they let an entry describe a change
// that no collector saw (kind, what, where, via) or carry the date a
// withheld reason is due.
type whyEntry struct {
	Date     string   `json:"date"`
	Operator string   `json:"operator"`
	Window   string   `json:"window"`
	Why      string   `json:"why"`
	Refs     []string `json:"refs"`
	Kind     string   `json:"kind,omitempty"`  // shell | release | settings | run
	What     string   `json:"what,omitempty"`  // plain action text
	Where    string   `json:"where,omitempty"` // "a fleet server", a service name
	Via      string   `json:"via,omitempty"`   // admin-tunnel | public | console | cli
	Keys     []string `json:"keys,omitempty"`  // setting names, never values
	Until    string   `json:"until,omitempty"` // YYYY-MM-DD a withheld reason is due
}

func (e whyEntry) key() string {
	h := sha256.Sum256([]byte(e.Date + "\x00" + e.Operator + "\x00" + e.Window + "\x00" + e.Why))
	return hex.EncodeToString(h[:8])
}

var winRe = regexp.MustCompile(`^(\d{2}):(\d{2})\s*[–-]\s*(\d{2}):(\d{2})`)

func utcMins(t time.Time) int { return t.Hour()*60 + t.Minute() }

// entryFor is the old ssh.html join, kept exactly so the history reads the
// same: same operator and UTC date; one candidate wins outright; else the
// overlapping window, else the nearest by midpoint; a window-less entry is
// a weak match.
func entryFor(start, end time.Time, operator string, entries []whyEntry) int {
	day := start.Format("2006-01-02")
	var cand []int
	for i, e := range entries {
		if e.Operator == operator && e.Date == day {
			cand = append(cand, i)
		}
	}
	if len(cand) == 0 {
		return -1
	}
	if len(cand) == 1 {
		return cand[0]
	}
	s0 := utcMins(start)
	s1 := utcMins(end)
	if s1 < s0 {
		s1 = s0
	}
	best, bestScore := -1, 1e9
	for _, i := range cand {
		m := winRe.FindStringSubmatch(entries[i].Window)
		if m == nil {
			if best < 0 {
				best, bestScore = i, 720
			}
			continue
		}
		e0 := atoi(m[1])*60 + atoi(m[2])
		e1 := atoi(m[3])*60 + atoi(m[4])
		dist := 0.0
		if !(s0 <= e1 && e0 <= s1) {
			dist = abs(float64(s0+s1)/2 - float64(e0+e1)/2)
		}
		if dist < bestScore {
			best, bestScore = i, dist
		}
	}
	return best
}

func atoi(s string) int { n, _ := strconv.Atoi(s); return n }
func abs(f float64) float64 {
	if f < 0 {
		return -f
	}
	return f
}

// withheldReason reads the "(withheld: security)" tombstone convention.
func withheldReason(why string) string {
	why = strings.TrimSpace(why)
	if strings.HasPrefix(why, "(withheld:") && strings.HasSuffix(why, ")") {
		return strings.TrimSpace(strings.TrimSuffix(strings.TrimPrefix(why, "(withheld:"), ")"))
	}
	return ""
}

type accessRow struct {
	ID, Actor, Kind, Action, Target, Via, Keys, Why, Withheld, Until, Origin string
	TS, End                                                                  time.Time
	Refs                                                                     []string
}

// buildAccessRows is pure: sessions + entries in, rows out.
func buildAccessRows(sessions []sshSession, entries []whyEntry) []accessRow {
	used := make([]bool, len(entries))
	var out []accessRow
	for _, ss := range sessions {
		st, err1 := time.Parse(time.RFC3339, ss.Start)
		en, err2 := time.Parse(time.RFC3339, ss.End)
		if err1 != nil || err2 != nil || ss.ID == "" {
			continue
		}
		r := accessRow{
			ID: "eb:" + ss.ID, TS: st.UTC(), End: en.UTC(), Actor: ss.Operator, Kind: "shell",
			Action: "Shell session on the old router server", Origin: "elevenbox", Via: "public",
		}
		if ss.Source == "wireguard" {
			r.Via = "admin-tunnel"
		}
		if i := entryFor(r.TS, r.End, ss.Operator, entries); i >= 0 {
			used[i] = true
			applyEntry(&r, entries[i])
		}
		out = append(out, r)
	}
	for i, e := range entries {
		if used[i] {
			continue
		}
		day, err := time.Parse("2006-01-02", e.Date)
		if err != nil {
			continue
		}
		st, en := day.Add(12*time.Hour), day.Add(12*time.Hour)
		if m := winRe.FindStringSubmatch(e.Window); m != nil {
			st = day.Add(time.Duration(atoi(m[1])*60+atoi(m[2])) * time.Minute)
			en = day.Add(time.Duration(atoi(m[3])*60+atoi(m[4])) * time.Minute)
			if en.Before(st) {
				en = en.Add(24 * time.Hour)
			}
		}
		r := accessRow{ID: "hand:" + e.key(), TS: st, End: en, Actor: e.Operator, Kind: "shell",
			Action: "Shell session, recorded by hand", Origin: "hand"}
		applyEntry(&r, e)
		out = append(out, r)
	}
	sort.SliceStable(out, func(a, b int) bool { return out[a].TS.After(out[b].TS) })
	return out
}

func applyEntry(r *accessRow, e whyEntry) {
	r.Why = strings.TrimSpace(e.Why)
	if w := withheldReason(r.Why); w != "" {
		r.Withheld, r.Why = w, ""
	}
	r.Refs = e.Refs
	r.Until = e.Until
	if e.Kind != "" {
		r.Kind = e.Kind
	}
	if e.What != "" {
		r.Action = e.What
	} else if e.Where != "" && r.Origin == "hand" {
		r.Action = "Shell session on " + e.Where
	}
	if e.Where != "" && e.What != "" {
		r.Target = e.Where
	}
	if e.Via != "" {
		r.Via = e.Via
	}
	if len(e.Keys) > 0 {
		r.Keys = strings.Join(e.Keys, ",")
	}
}

// whyEntries merges the archived ssh-entries.json with the committed files,
// committed copies winning on a duplicate.
func (s *Server) whyEntries() []whyEntry {
	seen := map[string]bool{}
	var out []whyEntry
	paths, _ := fs.Glob(s.web, "ssh/*.json")
	for _, p := range paths {
		b, err := fs.ReadFile(s.web, p)
		if err != nil {
			continue
		}
		var e whyEntry
		if json.Unmarshal(b, &e) != nil || e.Date == "" {
			continue
		}
		if !seen[e.key()] {
			seen[e.key()] = true
			out = append(out, e)
		}
	}
	if b, ok := s.db.archiveBytes("ssh-entries.json"); ok {
		var arch []whyEntry
		if json.Unmarshal(b, &arch) == nil {
			for _, e := range arch {
				if e.Date != "" && !seen[e.key()] {
					seen[e.key()] = true
					out = append(out, e)
				}
			}
		}
	}
	return out
}

func (s *Server) rebuildAccess() error {
	var sessions []sshSession
	if b, ok := s.db.archiveBytes("ssh-sessions.json"); ok {
		var doc struct {
			Sessions []sshSession `json:"sessions"`
		}
		if json.Unmarshal(b, &doc) == nil {
			sessions = doc.Sessions
		}
	}
	rows := buildAccessRows(sessions, s.whyEntries())
	tx, err := s.db.sql.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.Exec(`DELETE FROM access_rows`); err != nil {
		return err
	}
	for _, r := range rows {
		refs, _ := json.Marshal(nonNil(r.Refs))
		if _, err := tx.Exec(`INSERT OR REPLACE INTO access_rows(id,ts,end_ts,actor,kind,action,target,via,keys,why,refs,withheld,until,origin) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)`,
			r.ID, r.TS.Unix(), r.End.Unix(), r.Actor, r.Kind, r.Action, r.Target, r.Via, r.Keys, r.Why, string(refs), r.Withheld, r.Until, r.Origin); err != nil {
			return err
		}
	}
	return tx.Commit()
}

func nonNil(s []string) []string {
	if s == nil {
		return []string{}
	}
	return s
}

// ---- prompt ledger: the frozen registry ---------------------------------------------

type registrySession struct {
	ID          string         `json:"id"`
	Contributor string         `json:"contributor"`
	Models      []string       `json:"models"`
	Started     string         `json:"started_at"`
	Ended       string         `json:"ended_at"`
	Prompts     int            `json:"prompts"`
	Redactions  int            `json:"redactions"`
	FirstPrompt string         `json:"first_prompt"`
	Summary     string         `json:"summary"`
	Withheld    string         `json:"withheld"`
	Redacted    map[string]int `json:"redacted"`
}

var ghRefRe = regexp.MustCompile(`https://github\.com/[\w.-]+/[\w.-]+(?:/(?:issues|pull)/\d+)?\s*$`)

// sessionTitle turns a registry summary ("Fix the thing https://github.com/…")
// into a title and the link it ends with.
func sessionTitle(rs registrySession) (title, link string) {
	sum := strings.TrimSpace(rs.Summary)
	if m := ghRefRe.FindString(sum); m != "" {
		link = strings.TrimSpace(m)
		sum = strings.TrimSpace(strings.TrimSuffix(sum, m))
		if !strings.Contains(link, "/issues/") && !strings.Contains(link, "/pull/") {
			link = "" // a bare repo URL names nothing in particular
		}
	}
	if sum == "" {
		sum = shorten(rs.FirstPrompt, 90)
	}
	if sum == "" {
		// A session with no typed prompt (a resumed or empty one) still
		// needs words for its link.
		sum = "A session with no typed prompt"
		if rs.Prompts > 0 {
			sum = "Untitled session"
		}
	}
	return sum, link
}

func shorten(s string, n int) string {
	s = strings.Join(strings.Fields(s), " ")
	r := []rune(s)
	if len(r) <= n {
		return s
	}
	cut := string(r[:n])
	if i := strings.LastIndex(cut, " "); i > n/2 {
		cut = cut[:i]
	}
	return strings.TrimRight(cut, ",.;: ") + "…"
}

func (s *Server) rebuildPrompts() error {
	// Everything is read from the archive first: the database has one
	// connection, and the transaction below holds it.
	type promptRow struct {
		session, text string
		n             int
		ts            int64
	}
	type sessRow struct {
		rs              registrySession
		st, en          int64
		title, link, lt string
		transcript      string
	}
	var sessions []sessRow
	var prompts []promptRow
	var contributors struct {
		Contributors []struct {
			Slug string `json:"slug"`
		} `json:"contributors"`
	}
	if b, ok := s.db.archiveBytes("prompts/contributors.json"); ok {
		_ = json.Unmarshal(b, &contributors)
	}
	for _, c := range contributors.Contributors {
		if c.Slug == "" || strings.ContainsAny(c.Slug, "/.") {
			continue
		}
		dir := "prompts/" + c.Slug
		var idx struct {
			Sessions []registrySession `json:"sessions"`
		}
		if b, ok := s.db.archiveBytes(dir + "/index.json"); ok {
			_ = json.Unmarshal(b, &idx)
		}
		issues := map[string]struct {
			Title string `json:"title"`
		}{}
		if b, ok := s.db.archiveBytes(dir + "/issues.json"); ok {
			_ = json.Unmarshal(b, &issues)
		}
		for _, rs := range idx.Sessions {
			st, _ := time.Parse(time.RFC3339, rs.Started)
			en, _ := time.Parse(time.RFC3339, rs.Ended)
			title, link := sessionTitle(rs)
			r := sessRow{rs: rs, st: st.Unix(), en: en.Unix(), title: title, link: link, lt: issues[link].Title}
			if rs.Withheld == "" && s.db.haveArchive(dir+"/"+rs.ID+".jsonl") {
				r.transcript = dir + "/" + rs.ID + ".jsonl"
			}
			if rs.Withheld != "" {
				r.title = ""
			}
			sessions = append(sessions, r)
		}
		var pr struct {
			Prompts []struct {
				S  string `json:"s"`
				TS string `json:"ts"`
				N  int    `json:"n"`
				T  string `json:"t"`
			} `json:"prompts"`
		}
		if b, ok := s.db.archiveBytes(dir + "/prompts.json"); ok {
			_ = json.Unmarshal(b, &pr)
		}
		for _, p := range pr.Prompts {
			ts, _ := time.Parse(time.RFC3339, p.TS)
			prompts = append(prompts, promptRow{session: p.S, n: p.N, ts: ts.Unix(), text: p.T})
		}
	}
	tx, err := s.db.sql.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.Exec(`DELETE FROM prompt_sessions WHERE origin='registry'`); err != nil {
		return err
	}
	if _, err := tx.Exec(`DELETE FROM prompts WHERE session NOT IN (SELECT id FROM prompt_sessions)`); err != nil {
		return err
	}
	for _, r := range sessions {
		rs := r.rs
		if _, err := tx.Exec(`INSERT OR REPLACE INTO prompt_sessions(id,contributor,started,ended,models,prompts,redactions,title,link,link_title,withheld,transcript,out_tokens,origin)
			VALUES(?,?,?,?,?,?,?,?,?,?,?,?,NULL,'registry')`,
			rs.ID, rs.Contributor, r.st, r.en, strings.Join(rs.Models, ","), rs.Prompts, rs.Redactions,
			r.title, r.link, r.lt, rs.Withheld, r.transcript); err != nil {
			return err
		}
	}
	for _, p := range prompts {
		if _, err := tx.Exec(`INSERT OR REPLACE INTO prompts(session,n,ts,text) VALUES(?,?,?,?)`, p.session, p.n, p.ts, p.text); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// ---- carbon: the frozen built entries ------------------------------------------------

type builtEntry struct {
	Start, End               time.Time
	Source, Basis, Note      string
	Sessions                 *int
	OutTokens                int64
	KgLow, KgCentral, KgHigh float64
}

type carbonDoc struct {
	Built struct {
		Factors struct {
			Low, Central, High float64
		} `json:"factors_mg_co2e_per_output_token"`
		Entries []struct {
			PeriodStart  string  `json:"period_start"`
			PeriodEnd    string  `json:"period_end"`
			Source       string  `json:"source"`
			Basis        string  `json:"basis"`
			Sessions     *int    `json:"sessions"`
			OutputTokens int64   `json:"output_tokens"`
			KgLow        float64 `json:"kg_low"`
			KgCentral    float64 `json:"kg_central"`
			KgHigh       float64 `json:"kg_high"`
			Note         string  `json:"note"`
		} `json:"entries"`
	} `json:"built"`
}

func (s *Server) rebuildCarbon() error {
	b, err := fs.ReadFile(s.web, "carbon.json")
	if err != nil {
		return err
	}
	var doc carbonDoc
	if err := json.Unmarshal(b, &doc); err != nil {
		return err
	}
	tx, err := s.db.sql.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.Exec(`DELETE FROM carbon_built`); err != nil {
		return err
	}
	for _, e := range doc.Built.Entries {
		st, _ := time.Parse(time.RFC3339, e.PeriodStart)
		en, _ := time.Parse(time.RFC3339, e.PeriodEnd)
		if _, err := tx.Exec(`INSERT INTO carbon_built(period_start,period_end,source,basis,sessions,output_tokens,kg_low,kg_central,kg_high,note) VALUES(?,?,?,?,?,?,?,?,?,?)`,
			st.Unix(), en.Unix(), e.Source, e.Basis, e.Sessions, e.OutputTokens, e.KgLow, e.KgCentral, e.KgHigh, e.Note); err != nil {
			return err
		}
	}
	if err := tx.Commit(); err != nil {
		return err
	}
	// After the commit: the database has one connection, and the
	// transaction holds it until then.
	if f := doc.Built.Factors; f.Central > 0 {
		s.db.set("carbon.factors", strconv.FormatFloat(f.Low, 'f', -1, 64)+" "+strconv.FormatFloat(f.Central, 'f', -1, 64)+" "+strconv.FormatFloat(f.High, 'f', -1, 64))
	}
	return nil
}

// rebuildAll refreshes every derived table. Cheap enough to run at boot and
// after every import or Amadan read.
func (s *Server) rebuildAll() {
	// Order matters: the registry rebuild drops prompt rows of sessions it
	// no longer knows, so Amadan's sessions are rebuilt after it.
	steps := []struct {
		name string
		f    func() error
	}{
		{"access", s.rebuildAccess}, {"prompts", s.rebuildPrompts}, {"amadan", s.rebuildAmadanSessions},
		{"carbon", s.rebuildCarbon}, {"incidents", s.rebuildIncidents},
	}
	for _, st := range steps {
		if err := st.f(); err != nil {
			log.Printf("status: rebuild %s: %v", st.name, err)
		}
	}
}
