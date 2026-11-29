package main

// 🤖 The pages, rendered on the server from SQLite with html/template (which
// escapes every value, so nothing from a ledger can become markup), and the
// routes that reach them. The design is the signed-off mockups of
// 2026-11-28 (~/elevenmessenger/status-mockups, NOTES.md there): every page
// opens with its answer as one sentence, states are a glyph plus a word plus
// a colour, and the copy is the mockups' except where a sentence would
// claim something this app does not do.

import (
	"bytes"
	"embed"
	"encoding/json"
	"fmt"
	"html/template"
	"io/fs"
	"log"
	"math"
	"net/http"
	"path"
	"strconv"
	"strings"
	"time"
)

//go:embed web/templates/*.html web/static/*
var webFS embed.FS

type pages struct{ t map[string]*template.Template }

func mustPages() *pages {
	funcs := template.FuncMap{
		"num": num, "count": count, "plural": plural, "pct": pct, "ms": msText,
		"hm": hm, "shortDay": shortDay, "longDate": longDate, "dayHM": dayHM,
		"kg": kg, "lb": lb, "tokens": tokens, "first": firstName,
		"iso":           func(t time.Time) string { return t.UTC().Format(time.RFC3339) },
		"chip":          chipFor,
		"ago":           ago,
		"joinAnd":       joinAnd,
		"kgRange":       kgRange,
		"tokShort":      tokShort,
		"withheldWords": withheldWords,
		"linkLabel":     linkLabel,
		"capFirst":      capFirst,
		"build":         func() string { return buildVersion },
		"slice": func(xs []string, from int) []string {
			if from > len(xs) {
				return nil
			}
			return xs[from:]
		},
		"monthName": func(t time.Time) string { return t.UTC().Format("January") },
		"deref": func(p *int64) int64 {
			if p == nil {
				return 0
			}
			return *p
		},
		"isoUnix": func(u int64) string { return time.Unix(u, 0).UTC().Format(time.RFC3339) },
		"hmUnix":  func(u int64) string { return hm(time.Unix(u, 0)) },
		"reverse": func(xs []timelineItem) []timelineItem {
			out := make([]timelineItem, len(xs))
			for i, x := range xs {
				out[len(xs)-1-i] = x
			}
			return out
		},
		"calmArgs": func(c calmView, tall bool, label string) map[string]any {
			return map[string]any{"Calm": c, "Tall": tall, "Label": label}
		},
		"miles":        func(km float64) float64 { return km * milesPerKm },
		"round":        func(f float64) int { return int(math.Round(f)) },
		"f1":           func(f float64) string { return strconv.FormatFloat(math.Round(f*10)/10, 'f', -1, 64) },
		"f2":           func(f float64) string { return strconv.FormatFloat(f, 'f', -1, 64) },
		"add":          func(a, b float64) float64 { return a + b },
		"mul":          func(a, b float64) float64 { return a * b },
		"pctWhole":     func(f float64) string { return strconv.Itoa(int(math.Round(f*100))) + "%" },
		"tableVersion": func() string { return amadanTableVersion + " (" + amadanTableDate + ")" },
	}
	p := &pages{t: map[string]*template.Template{}}
	names, _ := fs.Glob(webFS, "web/templates/*.html")
	for _, n := range names {
		base := path.Base(n)
		if base == "layout.html" {
			continue
		}
		t := template.Must(template.New("layout.html").Funcs(funcs).ParseFS(webFS, "web/templates/layout.html", n))
		p.t[strings.TrimSuffix(base, ".html")] = t
	}
	return p
}

type chip struct{ Class, Glyph, Word string }

// chipFor is the one table of state chips: glyph + word + colour, never
// colour alone.
func chipFor(state string) chip {
	switch state {
	case "ok":
		return chip{"ok", "✓", "Working"}
	case "slow":
		return chip{"warn", "◐", "Slow"}
	case "down":
		return chip{"bad", "✕", "Down"}
	}
	return chip{"none", "○", "No checks yet"}
}

type pageBase struct {
	Title   string
	Nav     string // which main tab is current
	Now     time.Time
	Content any
}

func (s *Server) render(w http.ResponseWriter, code int, name, title, nav string, data any) {
	t, ok := s.pages.t[name]
	if !ok {
		http.Error(w, "no such page", http.StatusInternalServerError)
		return
	}
	var buf bytes.Buffer
	if err := t.Execute(&buf, pageBase{Title: title, Nav: nav, Now: s.now().UTC(), Content: data}); err != nil {
		log.Printf("status: render %s: %v", name, err)
		http.Error(w, "this page could not be drawn", http.StatusInternalServerError)
		return
	}
	setPageHeaders(w)
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-cache")
	w.WriteHeader(code)
	w.Write(buf.Bytes())
}

// setPageHeaders: the site never calls another host, and no page carries an
// inline script.
func setPageHeaders(w http.ResponseWriter) {
	w.Header().Set("Content-Security-Policy", "default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; script-src 'self'; connect-src 'self'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Referrer-Policy", "no-referrer")
}

func (s *Server) handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) { w.Write([]byte("ok " + buildVersion)) })
	mux.HandleFunc("POST /jobs/{name}", s.jobsHandler)
	mux.HandleFunc("GET /{$}", s.overviewPage)
	mux.HandleFunc("GET /service/{slug}", s.servicePage)
	mux.HandleFunc("GET /problems", s.problemsPage)
	mux.HandleFunc("GET /access", s.accessPage)
	mux.HandleFunc("GET /prompts", s.promptsPage)
	mux.HandleFunc("GET /prompts/s/{id}", s.sessionPage)
	mux.HandleFunc("GET /prompts/sessions.json", s.sessionsJSON)
	mux.HandleFunc("GET /carbon", s.carbonPage)
	mux.HandleFunc("GET /hardening.json", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "no-cache")
		w.Write(s.hardeningJSON())
	})
	static, _ := fs.Sub(webFS, "web/static")
	mux.Handle("GET /static/", http.StripPrefix("/static/", cacheFor(http.FileServerFS(static), "public, max-age=3600")))
	mux.HandleFunc("GET /hardening", s.hardeningPage)
	mux.HandleFunc("GET /security", s.securityPage)
	mux.HandleFunc("GET /books", s.booksPage)
	mux.HandleFunc("GET /economics", s.economicsPage)
	mux.HandleFunc("GET /funding", s.fundingPage)
	mux.HandleFunc("GET /contributors", s.contributorsPage)
	mux.HandleFunc("GET /music", s.musicPage)
	mux.HandleFunc("GET /roadmap", s.roadmapPage)
	mux.HandleFunc("GET /milestones", s.milestonesPage)
	redirectLegacy(mux)
	mux.HandleFunc("GET /", s.fallback)
	return mux
}

func cacheFor(h http.Handler, cc string) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", cc)
		h.ServeHTTP(w, r)
	})
}

// fallback serves, in order: a committed web/status data file (the JSON
// behind the pages, waterfall.js, the icon), then the archive (every file
// the old site published: transcripts, feeds), then the not-found page. An
// old-style page is never drawn: the ones with a new home are redirected
// above, and any other .html path is not found.
func (s *Server) fallback(w http.ResponseWriter, r *http.Request) {
	p := strings.TrimPrefix(path.Clean(r.URL.Path), "/")
	if p == "" || strings.HasPrefix(p, ".") || strings.HasSuffix(p, ".go") || strings.HasSuffix(p, ".md") || isLegacyPage(p) {
		s.notFound(w)
		return
	}
	if b, err := fs.ReadFile(s.web, p); err == nil {
		setPageHeaders(w)
		w.Header().Set("Content-Type", contentType(p))
		w.Header().Set("Cache-Control", "no-cache")
		w.Write(b)
		return
	}
	setPageHeaders(w)
	if s.serveArchive(w, r, p) {
		return
	}
	s.notFound(w)
}

func (s *Server) notFound(w http.ResponseWriter) {
	s.render(w, http.StatusNotFound, "notfound", "Not found, Eleven status", "", nil)
}

// ---- overview -----------------------------------------------------------------

type dayView struct {
	Class, Title string
}

type calmView struct {
	Cells   []dayView
	Summary string // the same facts in words, beside the line and as its label
	From    time.Time
}

func (s *Server) calm(service string, n int, label string) calmView {
	cells := s.days(service, n)
	words := map[string]string{"ok": "working", "slow": "slower than usual", "down": "down", "nodata": "no checks recorded"}
	v := calmView{From: cells[0].Day}
	var down, slow, none int
	first := -1
	for i, c := range cells {
		cls := ""
		if c.State != "ok" {
			cls = c.State
		}
		if n-1-i >= 30 {
			cls += " old"
		}
		if i == n-1 {
			cls += " today"
		}
		v.Cells = append(v.Cells, dayView{Class: strings.TrimSpace(cls), Title: shortDay(c.Day) + ": " + words[c.State]})
		switch c.State {
		case "down":
			down++
		case "slow":
			slow++
		case "nodata":
			none++
		}
		if c.State != "nodata" && first < 0 {
			first = i
		}
	}
	var parts []string
	if down == 0 && slow == 0 {
		parts = append(parts, "No outages and no slow days")
	} else {
		if down > 0 {
			parts = append(parts, count(down, "day with an outage", "days with an outage"))
		}
		if slow > 0 {
			parts = append(parts, count(slow, "day", "days")+" slower than usual")
		}
	}
	sum := capFirst(strings.Join(parts, ", ")) + "."
	switch {
	case first < 0:
		sum = "No checks recorded yet."
	case first > 0 && none == first:
		sum += " Checks began on " + longDate(cells[first].Day) + ", so earlier days have no record."
	case none > 0:
		sum += " " + capFirst(count(none, "day", "days")) + " with no checks recorded."
	}
	v.Summary = sum
	if label != "" {
		v.Summary = sum
	}
	return v
}

type svcRow struct {
	service
	State   string
	Chip    chip
	Calm    calmView
	Uptime  string
	Problem bool
}

type leadView struct {
	Chip      chip
	Headline  string
	Then      string
	Strong    string
	Checked   time.Time
	HasChecks bool
}

type incidentView struct {
	incident
	Name, Title, Body, NoteText string
	Chip                        chip
	Slug                        string
}

func (s *Server) incidentView(in incident) incidentView {
	svc, _ := serviceBySlug(s.services, in.Service)
	v := incidentView{incident: in, Name: svc.Name, Slug: svc.Slug}
	worst := "slow"
	if in.Worst == "down" {
		worst = "down"
	}
	if in.Open() {
		v.Title = fmt.Sprintf("%s %s %s", svc.Name, svc.Verb(true), worst)
		v.Chip = chip{"warn quiet", "◐", "Ongoing"}
		if in.Worst == "down" {
			v.Chip = chip{"bad quiet", "✕", "Ongoing"}
		}
	} else {
		v.Title = fmt.Sprintf("%s %s %s for %s", svc.Name, svc.Verb(false), worst, span(in.Started, in.Ended))
		if span(in.Started, in.Ended) == "" {
			v.Title = fmt.Sprintf("%s %s briefly %s", svc.Name, svc.Verb(false), worst)
		}
		v.Chip = chip{"ok quiet", "✓", "Fixed"}
	}
	if in.Worst == "down" {
		v.Body = "Checks could not get a proper answer from the service."
	} else {
		v.Body = "Checks took up to " + msText(in.PeakMs) + " to answer, against 2 seconds normally allowed."
	}
	if in.Note != nil {
		v.NoteText = in.Note.Summary
	}
	return v
}

type overviewView struct {
	Lead     leadView
	Calm     calmView
	PassRate string
	Services []svcRow
	Problems []incidentView
	Record   recordView
	NoFleet  bool
}

type recordView struct {
	Changes, Missing int
	Sessions         int
	Intact           integrity
	CarbonKg         float64
}

func (s *Server) overviewPage(w http.ResponseWriter, r *http.Request) {
	now := s.now().UTC()
	v := overviewView{NoFleet: true}
	var problems []svcRow
	var lastCheck time.Time
	for _, svc := range s.services {
		row := svcRow{service: svc, State: "nodata"}
		if p, ok := s.latest(svc.Slug); ok {
			row.State = p.State
			if p.TS.After(lastCheck) {
				lastCheck = p.TS
			}
		}
		row.Chip = chipFor(row.State)
		row.Calm = s.calm(svc.Slug, 90, "")
		row.Uptime = pct(s.passRate(svc.Slug, now.AddDate(0, 0, -90)))
		row.Problem = row.State == "slow" || row.State == "down"
		if row.Problem {
			problems = append(problems, row)
		}
		v.Services = append(v.Services, row)
	}
	v.Calm = s.calm("", 90, "")
	v.PassRate = pct(s.passRate("", now.AddDate(0, 0, -90)))
	v.Lead = s.overviewLead(problems, lastCheck)
	for _, in := range s.incidents("", now.AddDate(0, 0, -30)) {
		if len(v.Problems) == 5 {
			break
		}
		v.Problems = append(v.Problems, s.incidentView(in))
	}
	v.Record = s.recordView()
	s.render(w, http.StatusOK, "overview", "Eleven status", "status", v)
}

func (s *Server) overviewLead(problems []svcRow, last time.Time) leadView {
	l := leadView{Checked: last, HasChecks: !last.IsZero()}
	if !l.HasChecks {
		l.Chip = chip{"none big", "○", "No checks yet"}
		l.Headline = "No checks have run yet."
		l.Then = "The first check runs within 5 minutes of this site starting."
		return l
	}
	if len(problems) == 0 {
		l.Chip = chip{"ok big", "✓", "All working"}
		l.Headline = "Everything is working."
		l.Then = "All " + count(len(s.services), "service", "services") + " passed their last check."
		if len(s.services) == 1 {
			l.Then = "The service passed its last check."
		}
		return l
	}
	var down, slow []svcRow
	for _, p := range problems {
		if p.State == "down" {
			down = append(down, p)
		} else {
			slow = append(slow, p)
		}
	}
	phrase := func(rows []svcRow, word string) string {
		names := make([]string, len(rows))
		for i, r := range rows {
			names[i] = r.Name
		}
		verb := rows[0].Verb(true)
		if len(rows) > 1 {
			verb = "are"
		}
		return joinAnd(names) + " " + verb + " " + word + "."
	}
	var parts []string
	if len(down) > 0 {
		l.Chip = chip{"bad big", "✕", "Down"}
		parts = append(parts, phrase(down, "down"))
	} else {
		l.Chip = chip{"warn big", "◐", "Slower than usual"}
	}
	if len(slow) > 0 {
		parts = append(parts, phrase(slow, "slow"))
	}
	if len(problems) < len(s.services) {
		parts = append(parts, "Everything else is working.")
	}
	l.Headline = strings.Join(parts, " ")
	// The first open problem's own words, then a person's note if there is one.
	for _, in := range s.incidents("", s.now().AddDate(0, 0, -7)) {
		if !in.Open() {
			continue
		}
		iv := s.incidentView(in)
		l.Then = "Since " + hm(in.Started) + " GMT, " + strings.ToLower(iv.Body[:1]) + iv.Body[1:]
		if iv.NoteText != "" {
			l.Strong = iv.NoteText
		}
		break
	}
	return l
}

func (s *Server) recordView() recordView {
	now := s.now()
	var rv recordView
	cut := now.Add(-20 * time.Minute).Unix()
	_ = s.db.sql.QueryRow(`SELECT COUNT(*), COALESCE(SUM(why='' AND withheld=''),0) FROM access_rows WHERE ts >= ? AND end_ts <= ?`,
		now.AddDate(0, 0, -30).Unix(), cut).Scan(&rv.Changes, &rv.Missing)
	_ = s.db.sql.QueryRow(`SELECT COUNT(*) FROM prompt_sessions`).Scan(&rv.Sessions)
	rv.Intact = s.integrityState()
	rv.CarbonKg = s.carbon().Total.Central
	return rv
}

// ---- one service --------------------------------------------------------------------

type checkRow struct {
	TS   time.Time
	Chip chip
	Ms   string
	Over bool
}

type serviceView struct {
	Svc           service
	State         string
	Chip          chip
	Last          probeResult
	Next          time.Time
	Up90, Up30    string
	Median, Usual string
	ShowUsual     bool
	Build         string
	BuildSince    time.Time
	Calm          calmView
	Open          *incidentView
	Checks        []checkRow
	Past          []incidentView
}

func (s *Server) servicePage(w http.ResponseWriter, r *http.Request) {
	svc, ok := serviceBySlug(s.services, r.PathValue("slug"))
	if !ok {
		s.notFound(w)
		return
	}
	now := s.now().UTC()
	v := serviceView{Svc: svc, State: "nodata"}
	if p, ok := s.latest(svc.Slug); ok {
		v.Last, v.State = p, p.State
		v.Next = p.TS.Add(5 * time.Minute)
		v.Build = p.Build
		v.BuildSince = s.buildSince(svc.Slug, p.Build)
	}
	v.Chip = chipFor(v.State)
	v.Chip.Class += " big"
	if v.State == "slow" {
		v.Chip.Word = "Slower than usual"
	}
	v.Up90 = pct(s.passRate(svc.Slug, now.AddDate(0, 0, -90)))
	v.Up30 = pct(s.passRate(svc.Slug, now.AddDate(0, 0, -30)))
	v.Median = msText(s.medianMs(svc.Slug, now.Add(-time.Hour)))
	v.Usual = msText(s.medianMs(svc.Slug, now.AddDate(0, 0, -7)))
	v.ShowUsual = v.State == "slow" || v.State == "down"
	v.Calm = s.calm(svc.Slug, 90, svc.Name)
	for _, in := range s.incidents(svc.Slug, now.AddDate(0, 0, -100)) {
		iv := s.incidentView(in)
		if in.Open() && v.Open == nil {
			v.Open = &iv
			continue
		}
		v.Past = append(v.Past, iv)
	}
	for _, c := range s.recent(svc.Slug, 12) {
		cr := checkRow{TS: c.TS, Chip: chipFor(c.State), Ms: msText(c.Ms), Over: c.State != "ok"}
		switch c.State {
		case "ok":
			cr.Chip = chip{"ok quiet", "✓", "Passed"}
		case "slow":
			cr.Chip.Class += " quiet"
		case "down":
			cr.Chip.Class += " quiet"
			cr.Ms = "No answer"
			if c.Detail != "" && !strings.HasPrefix(c.Detail, "no answer") {
				cr.Ms = capFirst(c.Detail)
			}
		}
		v.Checks = append(v.Checks, cr)
	}
	s.render(w, http.StatusOK, "service", svc.Name+", Eleven status", "status", v)
}

func (s *Server) problemsPage(w http.ResponseWriter, r *http.Request) {
	var list []incidentView
	for _, in := range s.incidents("", time.Time{}) {
		list = append(list, s.incidentView(in))
	}
	s.render(w, http.StatusOK, "problems", "Every problem, Eleven status", "status", list)
}

// ---- access ledger ----------------------------------------------------------------

type accessItem struct {
	accessRow
	Span, Where  string
	Missing      bool
	ViaChip      *chip
	ViaText      string
	KeyList      []string
	RefLinks     []refLink
	FlaggedSince time.Time
}

type refLink struct{ URL, Text string }

type accessDay struct {
	Heading string
	Rows    []accessItem
}

type filterOpt struct {
	Value, Label string
	On           bool
}

type accessView struct {
	Total30, Missing30, Shell30, Public30, Withheld30 int
	People                                            []string
	Until                                             string
	Days                                              []accessDay
	Shown                                             int
	Q                                                 string
	Who                                               []filterOpt
	Kinds, Periods                                    []filterOpt
	OnlyMissing                                       bool
	ArchiveCount                                      int
	ArchiveFrom, ArchiveTo                            time.Time
	Updated                                           time.Time
}

func opts(cur string, pairs ...string) []filterOpt {
	var out []filterOpt
	for i := 0; i+1 < len(pairs); i += 2 {
		out = append(out, filterOpt{Value: pairs[i], Label: pairs[i+1], On: pairs[i] == cur})
	}
	return out
}

func refLinks(refs []string) []refLink {
	var out []refLink
	for _, r := range refs {
		r = strings.TrimSpace(r)
		switch {
		case strings.Contains(r, "/pull/"):
			out = append(out, refLink{r, "Pull request " + path.Base(r)})
		case strings.Contains(r, "/issues/"):
			out = append(out, refLink{r, "Issue " + path.Base(r)})
		case strings.HasPrefix(r, "#") || isDigits(r):
			n := strings.TrimPrefix(r, "#")
			out = append(out, refLink{"https://github.com/elevenmessenger/messenger/pull/" + n, "Pull request " + n})
		case strings.HasPrefix(r, "https://"):
			out = append(out, refLink{r, "Reference"})
		}
	}
	return out
}

func isDigits(s string) bool {
	if s == "" {
		return false
	}
	for _, c := range s {
		if c < '0' || c > '9' {
			return false
		}
	}
	return true
}

func (s *Server) readAccess(since time.Time) []accessRow {
	cut := s.now().Add(-20 * time.Minute).Unix()
	rows, err := s.db.sql.Query(`SELECT id, ts, end_ts, actor, kind, action, target, via, keys, why, refs, withheld, until, origin
		FROM access_rows WHERE ts >= ? AND end_ts <= ? ORDER BY ts DESC`, since.Unix(), cut)
	if err != nil {
		return nil
	}
	defer rows.Close()
	var out []accessRow
	for rows.Next() {
		var a accessRow
		var ts, en int64
		var refs string
		if rows.Scan(&a.ID, &ts, &en, &a.Actor, &a.Kind, &a.Action, &a.Target, &a.Via, &a.Keys, &a.Why, &refs, &a.Withheld, &a.Until, &a.Origin) != nil {
			continue
		}
		a.TS, a.End = time.Unix(ts, 0).UTC(), time.Unix(en, 0).UTC()
		_ = json.Unmarshal([]byte(refs), &a.Refs)
		out = append(out, a)
	}
	return out
}

func (s *Server) accessPage(w http.ResponseWriter, r *http.Request) {
	now := s.now().UTC()
	q := r.URL.Query()
	v := accessView{Q: strings.TrimSpace(q.Get("q")), OnlyMissing: q.Get("missing") == "1"}
	who, kind, days := q.Get("who"), q.Get("kind"), q.Get("days")
	if days == "" {
		days = "30"
	}
	all := s.readAccess(time.Time{})
	people := map[string]bool{}
	var actors []string
	for _, a := range all {
		if !people[a.Actor] {
			people[a.Actor] = true
			actors = append(actors, a.Actor)
		}
		if a.Origin == "elevenbox" {
			v.ArchiveCount++
			if v.ArchiveFrom.IsZero() || a.TS.Before(v.ArchiveFrom) {
				v.ArchiveFrom = a.TS
			}
			if a.TS.After(v.ArchiveTo) {
				v.ArchiveTo = a.TS
			}
		}
	}
	v.Who = []filterOpt{{Value: "", Label: "Everyone", On: who == ""}}
	for _, a := range actors {
		v.Who = append(v.Who, filterOpt{Value: a, Label: personLabel(a), On: who == a})
	}
	v.Kinds = opts(kind, "", "Every kind", "release", "Releases", "settings", "Settings and secrets", "shell", "Shell sessions", "run", "Restarts and commands")
	v.Periods = opts(days, "7", "Last 7 days", "30", "Last 30 days", "90", "Last 90 days", "all", "Since July 2026")
	month := now.AddDate(0, 0, -30)
	seen30 := map[string]bool{}
	var untils []string
	for _, a := range all {
		if a.TS.Before(month) {
			continue
		}
		v.Total30++
		if a.Why == "" && a.Withheld == "" {
			v.Missing30++
		}
		if a.Kind == "shell" {
			v.Shell30++
			if a.Via == "public" {
				v.Public30++
			}
		}
		if a.Withheld != "" {
			v.Withheld30++
			if a.Until != "" {
				untils = append(untils, a.Until)
			}
		}
		if !seen30[a.Actor] {
			seen30[a.Actor] = true
			v.People = append(v.People, a.Actor)
		}
	}
	if len(untils) > 0 {
		if t, err := time.Parse("2006-01-02", untils[0]); err == nil {
			v.Until = t.Format("2 January")
		}
	}
	var since time.Time
	switch days {
	case "7":
		since = now.AddDate(0, 0, -7)
	case "90":
		since = now.AddDate(0, 0, -90)
	case "all":
	default:
		since = month
	}
	needle := strings.ToLower(v.Q)
	byDay := map[string]int{}
	for _, a := range all {
		if a.TS.Before(since) || (who != "" && a.Actor != who) || (kind != "" && a.Kind != kind) {
			continue
		}
		missing := a.Why == "" && a.Withheld == ""
		if v.OnlyMissing && !missing {
			continue
		}
		if needle != "" && !strings.Contains(strings.ToLower(a.Action+" "+a.Why+" "+a.Target+" "+a.Actor+" "+a.Keys), needle) {
			continue
		}
		it := accessItem{accessRow: a, Span: span(a.TS, a.End), Missing: missing, RefLinks: refLinks(a.Refs), FlaggedSince: a.End}
		if a.Keys != "" {
			it.KeyList = strings.Split(a.Keys, ",")
		}
		switch a.Target {
		case "":
		case "a space":
			it.Where = "Space names are never published"
		default:
			it.Where = a.Target
		}
		switch a.Via {
		case "admin-tunnel":
			it.ViaChip = &chip{"ok quiet", "✓", "Admin tunnel"}
		case "public":
			it.ViaChip = &chip{"warn quiet", "◐", "Public internet"}
		case "console":
			it.ViaText = "Through the Carloku console"
		case "cli":
			it.ViaText = "Through the Carloku command line"
		}
		key := a.TS.Format("2006-01-02")
		i, ok := byDay[key]
		if !ok {
			v.Days = append(v.Days, accessDay{Heading: dayHeading(a.TS, now)})
			i = len(v.Days) - 1
			byDay[key] = i
		}
		v.Days[i].Rows = append(v.Days[i].Rows, it)
		v.Shown++
	}
	v.Updated = s.db.getTime("import.last")
	s.render(w, http.StatusOK, "access", "Access ledger, Eleven status", "access", v)
}

// ---- prompt ledger ------------------------------------------------------------------

type sessionRow struct {
	ID, Contributor, Title, Link, LinkTitle, Withheld, Models string
	Started, Ended                                            time.Time
	Prompts, Redactions                                       int
	OutTokens                                                 *int64
	HasTranscript                                             bool
	Origin, Transcript                                        string
}

func (s *Server) readSessions(where string, args ...any) []sessionRow {
	rows, err := s.db.sql.Query(`SELECT id, contributor, started, ended, models, prompts, redactions, title, link, link_title, withheld, transcript, out_tokens, origin FROM prompt_sessions `+where, args...)
	if err != nil {
		log.Printf("status: sessions: %v", err)
		return nil
	}
	defer rows.Close()
	var out []sessionRow
	for rows.Next() {
		var r sessionRow
		var st, en int64
		if rows.Scan(&r.ID, &r.Contributor, &st, &en, &r.Models, &r.Prompts, &r.Redactions, &r.Title, &r.Link, &r.LinkTitle, &r.Withheld, &r.Transcript, &r.OutTokens, &r.Origin) != nil {
			continue
		}
		r.Started, r.Ended = time.Unix(st, 0).UTC(), time.Unix(en, 0).UTC()
		r.HasTranscript = r.Transcript != "" || (r.Origin == "amadan" && r.Withheld == "")
		out = append(out, r)
	}
	return out
}

type promptsView struct {
	Intact                      integrity
	Sessions, Prompts, Redacted int
	Withheld                    int
	Rows                        []sessionRow
	Shown, Total                int
	Q                           string
	Who, Periods                []filterOpt
	OnlyRedacted                bool
	AmadanLast                  time.Time
	AmadanOn                    bool
}

func withheldWords(reason string) string {
	switch reason {
	case "security":
		return "Withheld for security. It stays on the record; its text does not."
	case "personal-safety":
		return "Withheld for someone's safety. It stays on the record; its text does not."
	case "third-party":
		return "Withheld because it holds other people's material. It stays on the record."
	case "beyond-intent":
		return "Withheld by its contributor. It stays on the record; its text does not."
	case "held-check":
		return "Held back: a check found something shaped like a secret, so nothing is published until it is removed."
	}
	return "Withheld by its contributor. It stays on the record; its text does not."
}

func (s *Server) promptsPage(w http.ResponseWriter, r *http.Request) {
	now := s.now().UTC()
	q := r.URL.Query()
	v := promptsView{Q: strings.TrimSpace(q.Get("q")), OnlyRedacted: q.Get("redacted") == "1",
		Intact: s.integrityState(), AmadanOn: s.cfg.amadanToken != "", AmadanLast: s.db.getTime("amadan.last")}
	who, days := q.Get("who"), q.Get("days")
	if days == "" {
		days = "all"
	}
	_ = s.db.sql.QueryRow(`SELECT COUNT(*), COALESCE(SUM(prompts),0), COALESCE(SUM(redactions),0), COALESCE(SUM(withheld != ''),0) FROM prompt_sessions`).
		Scan(&v.Sessions, &v.Prompts, &v.Redacted, &v.Withheld)
	v.Total = v.Sessions
	var contributors []string
	crow, err := s.db.sql.Query(`SELECT contributor, COUNT(*) FROM prompt_sessions GROUP BY contributor ORDER BY COUNT(*) DESC`)
	if err == nil {
		for crow.Next() {
			var c string
			var n int
			if crow.Scan(&c, &n) == nil {
				contributors = append(contributors, c)
			}
		}
		crow.Close()
	}
	v.Who = []filterOpt{{Value: "", Label: "Everyone", On: who == ""}}
	for _, c := range contributors {
		v.Who = append(v.Who, filterOpt{Value: c, Label: firstName(c), On: who == c})
	}
	v.Periods = opts(days, "7", "Last 7 days", "30", "Last 30 days", "all", "Since June 2026")
	where := []string{"1=1"}
	var args []any
	switch days {
	case "7":
		where, args = append(where, "started >= ?"), append(args, now.AddDate(0, 0, -7).Unix())
	case "30":
		where, args = append(where, "started >= ?"), append(args, now.AddDate(0, 0, -30).Unix())
	}
	if who != "" {
		where, args = append(where, "contributor = ?"), append(args, who)
	}
	if v.OnlyRedacted {
		where = append(where, "redactions > 0")
	}
	if v.Q != "" {
		like := "%" + strings.NewReplacer(`\`, `\\`, "%", `\%`, "_", `\_`).Replace(v.Q) + "%"
		where = append(where, `(title LIKE ? ESCAPE '\' OR id IN (SELECT session FROM prompts WHERE text LIKE ? ESCAPE '\'))`)
		args = append(args, like, like)
	}
	v.Rows = s.readSessions("WHERE "+strings.Join(where, " AND ")+" ORDER BY started DESC LIMIT 500", args...)
	v.Shown = len(v.Rows)
	s.render(w, http.StatusOK, "prompts", "Prompt ledger, Eleven status", "prompts", v)
}

func (s *Server) sessionsJSON(w http.ResponseWriter, r *http.Request) {
	type out struct {
		ID          string `json:"id"`
		Contributor string `json:"contributor"`
		Started     string `json:"started_at"`
		Ended       string `json:"ended_at"`
		Models      string `json:"models,omitempty"`
		Prompts     int    `json:"prompts"`
		Redactions  int    `json:"redactions"`
		Title       string `json:"title,omitempty"`
		Withheld    string `json:"withheld,omitempty"`
		Transcript  string `json:"transcript,omitempty"`
		Source      string `json:"source"`
	}
	var list []out
	for _, r := range s.readSessions("ORDER BY started DESC") {
		o := out{ID: r.ID, Contributor: r.Contributor, Started: r.Started.Format(time.RFC3339), Ended: r.Ended.Format(time.RFC3339),
			Models: r.Models, Prompts: r.Prompts, Redactions: r.Redactions, Title: r.Title, Withheld: r.Withheld, Source: r.Origin}
		if r.Transcript != "" {
			o.Transcript = "/" + r.Transcript
		}
		list = append(list, o)
	}
	w.Header().Set("Cache-Control", "no-cache")
	writeJSON(w, http.StatusOK, map[string]any{"generated_at": s.now().UTC().Format(time.RFC3339), "sessions": list})
}

func (s *Server) sessionPage(w http.ResponseWriter, r *http.Request) {
	list := s.readSessions("WHERE id = ?", r.PathValue("id"))
	if len(list) == 0 {
		s.notFound(w)
		return
	}
	sr := list[0]
	v := sessionPageView{Row: sr, WithheldText: withheldWords(sr.Withheld)}
	if sr.Withheld == "" {
		if sr.Origin == "amadan" {
			v.Turns, v.Cut = s.amadanTurns(sr.ID)
		} else if b, ok := s.db.archiveBytes(sr.Transcript); ok {
			v.Turns, v.Cut = transcriptTurns(b, maxTurns)
		}
	}
	title := sr.Title
	if title == "" {
		title = "A withheld session"
	}
	v.Title = title
	s.render(w, http.StatusOK, "session", title+", Eleven status", "prompts", v)
}

// ---- carbon -----------------------------------------------------------------------

type chartBar struct {
	X, W, LabelX                   float64
	CountedY, CountedH, EstY, EstH float64
	LabelY                         float64
	Label, Month, Title            string
	HasCounted, HasEst             bool
}

type chartView struct {
	Bars  []chartBar
	Ticks []struct {
		Y     float64
		Label string
	}
	Desc string
}

type carbonPageView struct {
	carbonView
	DriveKm, EUDays float64
	Chart           chartView
	FirstSpan       carbonSpan
}

func niceStep(max float64) float64 {
	if max <= 0 {
		return 1
	}
	raw := max / 3
	mag := math.Pow(10, math.Floor(math.Log10(raw)))
	for _, m := range []float64{1, 2, 2.5, 5, 10} {
		if raw <= m*mag {
			return m * mag
		}
	}
	return 10 * mag
}

func buildChart(months []month) chartView {
	var cv chartView
	if len(months) == 0 {
		return cv
	}
	var max float64
	var peak month
	for _, m := range months {
		if t := m.Counted + m.Estimated; t > max {
			max, peak = t, m
		}
	}
	step := niceStep(max)
	top := step * math.Ceil(max/step)
	if top == 0 {
		top = 1
	}
	const x0, x1, y0, y1 = 56.0, 704.0, 220.0, 20.0
	for v := 0.0; v <= top+step/2; v += step {
		y := y0 - (v/top)*(y0-y1)
		cv.Ticks = append(cv.Ticks, struct {
			Y     float64
			Label string
		}{y, tokShort(v)})
	}
	slot := (x1 - x0) / float64(len(months))
	bw := math.Min(56, slot*0.6)
	for i, m := range months {
		b := chartBar{X: x0 + float64(i)*slot + (slot-bw)/2, W: bw, Month: m.Start.Format("Jan")}
		b.LabelX = b.X + bw/2
		ch := (m.Counted / top) * (y0 - y1)
		eh := (m.Estimated / top) * (y0 - y1)
		b.CountedY, b.CountedH = y0-ch, ch
		b.EstY, b.EstH = y0-ch-eh, eh
		b.HasCounted, b.HasEst = ch > 0.5, eh > 0.5
		b.LabelY = y0 - ch - eh - 8
		total := m.Counted + m.Estimated
		b.Label = tokShort(total)
		b.Title = m.Start.Format("Jan 2006") + ": " + tokens(total) + " output tokens"
		if m.Estimated > 0 {
			b.Title += ", " + tokens(m.Estimated) + " of them estimated"
		}
		cv.Bars = append(cv.Bars, b)
	}
	cv.Desc = fmt.Sprintf("Output tokens per month, %s to %s. Highest in %s at %s.",
		months[0].Start.Format("January 2006"), months[len(months)-1].Start.Format("January 2006"), peak.Start.Format("January"), tokens(max))
	return cv
}

func (s *Server) carbonPage(w http.ResponseWriter, r *http.Request) {
	cv := s.carbon()
	v := carbonPageView{carbonView: cv, Chart: buildChart(cv.Months)}
	v.DriveKm = cv.Total.Central / kgPerPetrolKm
	v.EUDays = cv.Total.Central / kgPerEUPerson
	if len(cv.Spans) > 0 {
		v.FirstSpan = cv.Spans[0]
	}
	s.render(w, http.StatusOK, "carbon", "Carbon tally, Eleven status", "carbon", v)
}

// linkLabel names a GitHub link: "pull request 457", "issue 819".
func linkLabel(u string) string {
	switch {
	case strings.Contains(u, "/pull/"):
		return "pull request " + path.Base(u)
	case strings.Contains(u, "/issues/"):
		return "issue " + path.Base(u)
	}
	return "a link"
}

// personLabel is a filter button's word for a person: the first name of a
// handle ("Paul"), or the whole label when it isn't a name ("Unknown key").
func personLabel(h string) string {
	if h == "unknown key" || h == "A contributor" {
		return capFirst(h)
	}
	return firstName(h)
}
