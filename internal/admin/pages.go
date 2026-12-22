package admin

import (
	"bytes"
	"cmp"
	"log"
	"net/http"
	"slices"
	"strings"
	"time"

	"lchat/internal/cloudreport"
)

// 🤖 The pages are server-rendered html/template inside Fiesta's sidebar
// shell (web/static/fiesta, unedited release files). On a phone the same
// markup is a list of sections, a page, and a page under that, with one row
// at the top that goes up a level.
//
// Everything on them is worked out here from cloud's report; the templates
// only lay it out.

// navItem is one section in the sidebar.
type navItem struct{ ID, Path, Name string }

var nav = []navItem{{"overview", "/overview", "Overview"}, {"teams", "/teams", "Teams"}, {"business", "/business", "Business"}}

// view is what the shell needs around a page's own content (Data).
type view struct {
	Title    string
	Section  string // the nav item this page is, or sits under
	Index    bool   // "/": on a phone, the list of sections
	UpPath   string // where the phone's top row goes, and what it says
	UpName   string
	Nav      []navItem
	Operator operator
	Stale    string // set when cloud is unreachable: when these figures are from
	Data     any

	CanInvite bool
}

func (s *server) render(w http.ResponseWriter, status int, name string, data any) {
	var b bytes.Buffer
	if err := s.pages.ExecuteTemplate(&b, name, data); err != nil {
		log.Printf("admin: render %s: %v", name, err)
		http.Error(w, "Something went wrong.", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.WriteHeader(status)
	_, _ = w.Write(b.Bytes())
}

// show renders a page inside the shell.
func (s *server) show(w http.ResponseWriter, status int, name string, v view) {
	v.Nav = nav
	if v.CanInvite = s.inviter != nil; v.CanInvite {
		v.Nav = append(slices.Clone(nav), navItem{"invitations", "/invitations", "Invitations"})
	}
	if v.UpPath == "" {
		v.UpPath, v.UpName = "/", "Sections"
	}
	s.render(w, status, name, v)
}

func (s *server) signinPage(w http.ResponseWriter, r *http.Request) {
	s.render(w, http.StatusOK, "signin.html", map[string]any{"Next": localPath(r.URL.Query().Get("next"))})
}

func (s *server) joinPage(w http.ResponseWriter, _ *http.Request) {
	s.render(w, http.StatusOK, "join.html", nil)
}

// figures wraps a page drawn from cloud's report. It fills in everything but
// the title and the data; draw returns the template to use, "" for not found.
func (s *server) figures(section string, draw func(*http.Request, cloudreport.Report, time.Time, *view) string) http.HandlerFunc {
	return s.page(func(w http.ResponseWriter, r *http.Request, op operator) {
		now := s.now()
		v := view{Section: section, Operator: op, Index: r.URL.Path == "/"}
		for _, n := range nav {
			if n.ID == section {
				v.Title = n.Name
			}
		}
		rep, old, err := s.source.report(r.Context(), now)
		if err != nil {
			s.show(w, http.StatusBadGateway, "nofigures.html", v)
			return
		}
		if old {
			at := time.Unix(rep.At, 0).UTC()
			v.Stale = at.Format("15:04 UTC on ") + date(rep.At, now)
		}
		name := draw(r, rep, now, &v)
		if name == "" {
			v.Title = "Not found"
			s.show(w, http.StatusNotFound, "notfound.html", v)
			return
		}
		s.show(w, http.StatusOK, name, v)
	})
}

// tile is one headline number.
type tile struct{ Name, Value, Detail string }

// team is one space as the pages write it.
type team struct {
	cloudreport.Space
	Title    string // its name, or its address when it has none to show
	PlanName string
	Path     string
	Size     string
	Created  string
	Reported string
}

func newTeam(sp cloudreport.Space, now time.Time) team {
	return team{Space: sp, Title: cmp.Or(sp.Name, sp.Host), PlanName: planName(sp), Path: "/teams/" + sp.Host,
		Size: size(sp.Storage), Created: date(sp.CreatedAt, now), Reported: ago(sp.ReportedAt, now)}
}

func planName(sp cloudreport.Space) string {
	switch sp.Plan {
	case "free":
		return "Free"
	case "demo":
		return "Demo"
	default:
		return cmp.Or(sp.PlanName, "Paid")
	}
}

// fullness is how much of its storage a team has used, 0 when it has no limit.
func fullness(sp cloudreport.Space) float64 {
	if sp.StorageCap <= 0 {
		return 0
	}
	return float64(sp.Storage) / float64(sp.StorageCap)
}

const nearlyFull = 0.9

// ---- Overview ----------------------------------------------------------------

type week struct {
	At     int // which of the 12, so a missing week leaves its gap in the line
	Start  string
	People int
}

type look struct{ Path, What, More string }

func (s *server) drawOverview(_ *http.Request, rep cloudreport.Report, now time.Time, v *view) string {
	t := cloudreport.Total(rep.Spaces)
	fresh := 0
	for _, sp := range rep.Spaces {
		c := time.Unix(sp.CreatedAt, 0).UTC()
		if sp.IsTeam() && c.Year() == now.UTC().Year() && c.Month() == now.UTC().Month() {
			fresh++
		}
	}
	people := tile{"People", num(t.People), ""}
	income := tile{"Monthly income", euro(t.NetEURMonth), ""}
	if before, ok := monthAgo(rep.Days, now); ok {
		people.Detail = change(float64(t.People), float64(before.People), func(f float64) string { return num(int(f)) })
		income.Detail = change(t.NetEURMonth, before.NetEURMonth, euro)
	}
	looks := worthALook(rep.Spaces, now)
	if s.inviter != nil {
		if n, err := s.db.expiringInvites(now); err != nil {
			log.Printf("admin: expiring invitations: %v", err)
		} else if n > 0 {
			looks = append(looks, look{"/invitations", count(n, "invitation expires", "invitations expire") + " this week", "Not used yet"})
		}
	}
	v.Data = map[string]any{
		"Tiles": []tile{{"Teams", num(t.Teams), num(fresh) + " new this month"}, people, income,
			{"Paying teams", num(t.Paying), num(t.Teams-t.Paying) + " on the free plan"}},
		"Weeks": weeks(rep.Days, now),
		"Look":  looks,
	}
	return "overview.html"
}

// monthAgo finds the totals from 30 days ago, or up to a week before that
// when cloud was asleep on the day.
func monthAgo(days []cloudreport.Day, now time.Time) (cloudreport.Day, bool) {
	to, from := day(now).AddDate(0, 0, -30).Format(time.DateOnly), day(now).AddDate(0, 0, -37).Format(time.DateOnly)
	for _, d := range slices.Backward(days) {
		if d.Day <= to {
			return d, d.Day >= from
		}
	}
	return cloudreport.Day{}, false
}

// weeks is the last 12 weeks, each as it stood on its last counted day. A
// week nobody counted is left out rather than guessed.
func weeks(days []cloudreport.Day, now time.Time) []week {
	monday := day(now).AddDate(0, 0, -(int(now.UTC().Weekday())+6)%7)
	var out []week
	for i := 11; i >= 0; i-- {
		start := monday.AddDate(0, 0, -7*i)
		from, to := start.Format(time.DateOnly), start.AddDate(0, 0, 7).Format(time.DateOnly)
		for _, d := range slices.Backward(days) {
			if d.Day >= from && d.Day < to {
				out = append(out, week{11 - i, start.Format("2 Jan"), d.People})
				break
			}
		}
	}
	return out
}

func worthALook(spaces []cloudreport.Space, now time.Time) []look {
	var failed, full, leaving []look
	for _, sp := range spaces {
		t := newTeam(sp, now)
		if sp.PaymentFailedAt > 0 {
			failed = append(failed, look{t.Path, t.Title + ": payment failed", ago(sp.PaymentFailedAt, now)})
		}
		if sp.IsTeam() && fullness(sp) >= nearlyFull {
			full = append(full, look{t.Path, t.Title + ": nearly out of storage", t.Size + " of " + size(sp.StorageCap)})
		}
		if sp.Cancelling {
			leaving = append(leaving, look{t.Path, t.Title + ": cancelling", "Ends " + date(sp.PaidUntil, now)})
		}
	}
	return slices.Concat(failed, full, leaving)
}

// ---- Teams -------------------------------------------------------------------

func drawTeams(_ *http.Request, rep cloudreport.Report, now time.Time, v *view) string {
	var teams []team
	var plans []string
	unfinished, demos := 0, 0
	for _, sp := range rep.Spaces {
		switch {
		case sp.IsTeam():
			t := newTeam(sp, now)
			teams = append(teams, t)
			if !slices.Contains(plans, t.PlanName) {
				plans = append(plans, t.PlanName)
			}
		case sp.Plan == "demo":
			demos++
		default:
			unfinished++
		}
	}
	slices.Sort(plans)
	var out []string
	if unfinished > 0 {
		out = append(out, count(unfinished, "space", "spaces")+" nobody finished setting up")
	}
	if demos > 0 {
		out = append(out, count(demos, "demo", "demos"))
	}
	v.Data = map[string]any{"Teams": teams, "Plans": plans, "Count": count(len(teams), "team", "teams"), "LeftOut": strings.Join(out, " and ")}
	return "teams.html"
}

func drawTeam(r *http.Request, rep cloudreport.Report, now time.Time, v *view) string {
	v.UpPath, v.UpName = "/teams", "Teams"
	for _, sp := range rep.Spaces {
		if sp.Host != r.PathValue("host") {
			continue
		}
		t := newTeam(sp, now)
		v.Title = t.Title
		of, brings := "No limit set", "Nothing"
		if sp.StorageCap > 0 {
			of = "Of " + size(sp.StorageCap)
		}
		if sp.Plan == "paid" {
			brings = euro(sp.NetEURYear/12) + " a month, after payment fees and VAT"
		}
		facts := []tile{{"Address", sp.Host, ""}, {"Brings in", brings, ""}, {"Created", t.Created, ""}, {"Last check-in", t.Reported, ""}}
		if sp.PaidUntil > 0 {
			facts = append(facts, tile{"Paid until", date(sp.PaidUntil, now), ""})
		}
		var notes []string
		if sp.PaymentFailedAt > 0 {
			notes = append(notes, "A payment failed on "+date(sp.PaymentFailedAt, now)+" and hasn’t gone through since.")
		}
		if fullness(sp) >= nearlyFull {
			notes = append(notes, "Nearly out of storage.")
		}
		if sp.Cancelling {
			notes = append(notes, "Cancelling. The plan ends on "+date(sp.PaidUntil, now)+".")
		}
		if !sp.SetUp {
			notes = append(notes, "Nobody has finished setting this space up.")
		}
		v.Data = map[string]any{"Team": t, "Notes": notes, "Facts": facts,
			"Tiles": []tile{{"People", num(sp.People), "Bots aren’t counted"}, {"Storage", t.Size, of}, {"Plan", t.PlanName, ""}}}
		return "team.html"
	}
	return ""
}

// ---- Business ----------------------------------------------------------------

type planRow struct {
	Name          string
	Teams, People int
	Income        float64
}

func drawBusiness(_ *http.Request, rep cloudreport.Report, now time.Time, v *view) string {
	t := cloudreport.Total(rep.Spaces)
	var plans []planRow
	leaving, next := 0, int64(0)
	for _, sp := range rep.Spaces {
		if !sp.IsTeam() {
			continue
		}
		name := planName(sp)
		i := slices.IndexFunc(plans, func(p planRow) bool { return p.Name == name })
		if i < 0 {
			i = len(plans)
			plans = append(plans, planRow{Name: name})
		}
		plans[i].Teams++
		plans[i].People += sp.People
		plans[i].Income += sp.NetEURYear / 12
		if sp.Cancelling {
			leaving++
			if next == 0 || sp.PaidUntil < next {
				next = sp.PaidUntil
			}
		}
	}
	slices.SortStableFunc(plans, func(a, b planRow) int { return cmp.Compare(b.Income, a.Income) })
	ends := "Nobody right now"
	if leaving > 0 {
		ends = "The next ends " + date(next, now)
	}
	costs := rep.Costs.HostingEURMonth + rep.Costs.AIEURThisMonth
	v.Data = map[string]any{"Plans": plans, "Tiles": []tile{
		{"Monthly income", euro(t.NetEURMonth), "After payment fees and VAT"},
		{"Running costs", euro(costs), "Estimated. AI is " + euro(rep.Costs.AIEURThisMonth) + " so far this month"},
		{"Left over", euro(t.NetEURMonth - costs), "Before wages"},
		{"Cancelling", num(leaving), ends},
	}}
	return "business.html"
}
