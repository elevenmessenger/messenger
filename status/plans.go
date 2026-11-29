package main

// 🤖 The last of the More pages: who builds Eleven (/contributors), what was
// playing while they did (/music), where it is going (/roadmap) and what has
// already happened (/milestones). Contributors and music read the committed
// JSON in web/status; the roadmap and milestones are written here and in
// their templates, and change by reviewed commit like the rest of the site.

import (
	"html/template"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"time"
)

// dataImage lets an image the feed carries inline (a contributor's avatar,
// an album cover) through html/template, which rightly refuses data: URLs
// it cannot vouch for. Only base64 PNG and JPEG pass; anything else shows
// no image.
func dataImage(s string) template.URL {
	for _, p := range []string{"data:image/png;base64,", "data:image/jpeg;base64,"} {
		if strings.HasPrefix(s, p) && !strings.ContainsAny(s[len(p):], "\"'<> \n") {
			return template.URL(s)
		}
	}
	return ""
}

// ---- contributors -------------------------------------------------------------

type contributorRow struct {
	ID, Name, Bio, URL, Kind string
	Avatar                   template.URL
	Commits                  int
	Share                    float64
}

type contributorsView struct {
	Has         bool
	AsOf        time.Time
	Rows        []contributorRow
	People, AIs int
	Total       int
}

func (s *Server) contributorsPage(w http.ResponseWriter, r *http.Request) {
	var d struct {
		Updated      string `json:"updated_at"`
		Contributors []struct {
			ID      string `json:"id"`
			Kind    string `json:"kind"`
			Name    string `json:"name"`
			Bio     string `json:"bio"`
			Commits int    `json:"commits"`
			URL     string `json:"url"`
			Avatar  string `json:"avatar"`
			Hidden  bool   `json:"hidden"`
		} `json:"contributors"`
	}
	var v contributorsView
	if s.readData("contributors.json", &d) {
		v.Has, v.AsOf = true, parseWhen(d.Updated)
		max := 1
		for _, c := range d.Contributors {
			if !c.Hidden && c.Commits > max {
				max = c.Commits
			}
		}
		for _, c := range d.Contributors {
			if c.Hidden {
				continue
			}
			row := contributorRow{ID: c.ID, Name: c.Name, Bio: c.Bio, Kind: c.Kind, Commits: c.Commits, Share: float64(c.Commits) / float64(max)}
			if strings.HasPrefix(c.URL, "https://") {
				row.URL = c.URL
			}
			if c.Kind == "ai" {
				v.AIs++
			} else {
				v.People++
				row.Avatar = dataImage(c.Avatar)
			}
			v.Total += c.Commits
			v.Rows = append(v.Rows, row)
		}
		sort.SliceStable(v.Rows, func(i, j int) bool { return v.Rows[i].Commits > v.Rows[j].Commits })
	}
	s.render(w, http.StatusOK, "contributors", "Contributors, Eleven status", "contributors", v)
}

// ---- music --------------------------------------------------------------------

type trackRow struct {
	TS                   time.Time
	Track, Artist, Album string
	SongURL, AlbumURL    string
	Listener, Source     string
	Signals              []string
	Art                  template.URL
}

type musicMonth struct {
	ID, Name string
	Tracks   []trackRow
}

type musicView struct {
	Has                                bool
	Last                               time.Time
	Tracks, Artists, Albums, Listeners int
	Months                             []musicMonth
}

func (s *Server) musicPage(w http.ResponseWriter, r *http.Request) {
	var idx struct {
		Updated string   `json:"updated_at"`
		Months  []string `json:"months"`
		Totals  struct {
			Tracks, Artists, Albums, Listeners int
		} `json:"totals"`
	}
	var v musicView
	if s.readData("music.json", &idx) {
		v.Has = true
		v.Tracks, v.Artists, v.Albums, v.Listeners = idx.Totals.Tracks, idx.Totals.Artists, idx.Totals.Albums, idx.Totals.Listeners
		months := append([]string(nil), idx.Months...)
		sort.Sort(sort.Reverse(sort.StringSlice(months)))
		for _, m := range months {
			mt, err := time.Parse("2006-01", m)
			if err != nil {
				continue
			}
			var shard struct {
				Albums map[string]string `json:"albums"`
				Tracks []struct {
					TS       string   `json:"ts"`
					Track    string   `json:"track"`
					Artist   string   `json:"artist"`
					Album    string   `json:"album"`
					Listener string   `json:"listener"`
					Source   string   `json:"source"`
					Signals  []string `json:"signals"`
					SongID   int64    `json:"song_id"`
					AlbumID  int64    `json:"album_id"`
				} `json:"tracks"`
			}
			if !s.readData("music-"+m+".json", &shard) {
				continue
			}
			mm := musicMonth{ID: "m-" + m, Name: mt.Format("January 2006")}
			for _, t := range shard.Tracks {
				row := trackRow{TS: parseWhen(t.TS), Track: t.Track, Artist: t.Artist, Album: t.Album, Listener: t.Listener, Source: t.Source, Signals: t.Signals}
				key := t.Track + " — " + t.Artist // the ledger's own key for art with no album id
				if t.SongID > 0 {
					row.SongURL = "https://song.link/i/" + strconv.FormatInt(t.SongID, 10)
				}
				if t.AlbumID > 0 {
					row.AlbumURL = "https://album.link/i/" + strconv.FormatInt(t.AlbumID, 10)
					key = strconv.FormatInt(t.AlbumID, 10)
				}
				row.Art = dataImage(shard.Albums[key])
				if row.TS.After(v.Last) {
					v.Last = row.TS
				}
				mm.Tracks = append(mm.Tracks, row)
			}
			sort.SliceStable(mm.Tracks, func(i, j int) bool { return mm.Tracks[i].TS.After(mm.Tracks[j].TS) })
			v.Months = append(v.Months, mm)
		}
		if v.Last.IsZero() {
			v.Last = parseWhen(idx.Updated)
		}
	}
	s.render(w, http.StatusOK, "music", "The music ledger, Eleven status", "music", v)
}

// ---- milestones ---------------------------------------------------------------

type milestone struct {
	Date        time.Time
	Title, Body string
	Session     string // the prompt ledger session it happened in
	Withheld    string // why that session is withheld, when it is
}

func day(s string) time.Time { t, _ := time.Parse("2006-01-02", s); return t }

// milestones are curated by hand and appended as moments land. A
// milestone's date is the date of its session. Where the session is
// withheld, the moment is still public; only the transcript is not.
var milestones = []milestone{
	{day("2026-06-27"), "Day one", "The first commit: an end to end encrypted group chat, private from the first line of code. The ledger's oldest surviving session is from the same day, so the record starts where the project does.", "d44f1f0e-f363-48f3-a231-7faeba75a1aa", ""},
	{day("2026-06-30"), "The encryption, explained", "The lock and key model written up for the first curious reader, at a beginner's level and an expert's, because both deserve a straight answer.", "8ae123e4-7fed-4d0b-b58a-af0c51274c87", ""},
	{day("2026-07-01"), "The house agents move in", "Claude, Eleven and the Announcer arrive as built-in members: welcome messages, release notes and a helper that lives in the chat.", "74557005-7c9f-42fb-82ea-da6bd2fcd499", ""},
	{day("2026-07-03"), "The iPhone app reaches TestFlight", "The first native iOS build goes up for testers, under the new Eleven Messenger developer account.", "d1e75cd1-160a-4e0f-934f-edd4f4bf46ec", ""},
	{day("2026-07-04"), "Choosing our own ground", "The search for a home off the hosting platform begins. A day later every space was served from a server we ran ourselves: one router, one program per space.", "ef26d8bc-b5ac-4781-b84d-df34dfb3b7cf", ""},
	{day("2026-07-05"), "The Mac app ships", "A signed, notarised download with the classic drag to Applications install, and automatic updates from the first release.", "cb607682-6c32-44f8-83c5-7fc4b4cfd899", ""},
	{day("2026-07-05"), "Preparing the open beta", "TestFlight's open beta is set up and the app readied for Apple's review.", "e931af25-e90b-4b9f-89d6-64977305c2d9", ""},
	{day("2026-07-07"), "Spaces go self serve", "Sign in with a passkey, press one button, and get a space of your own, with no operator in the loop.", "2b5a13fd-1393-47c7-b00c-c5980dadc9f5", ""},
	{day("2026-07-09"), "The service updates itself", "Signed release channels arrive: every space follows its chosen channel on its own, hourly, with no hands on the wheel.", "28b38705-1b54-40a9-b569-f796278bb428", ""},
	{day("2026-07-11"), "Billing goes live", "Paid plans arrive, with Stripe checkout and self serve manage and cancel.", "", "security"},
	{day("2026-07-11"), "The transparency ledgers begin", "The carbon tally and the contributor index go public, the first of the open ledgers this site belongs to.", "0e6d3bef-e7a3-49bb-ac6c-652df491b79c", ""},
	{day("2026-07-12"), "The registry publishes itself", "Every AI session behind Eleven goes on the public record, credentials redacted and noted in place. Its own build session is withheld: the security rule applies to the registry too.", "", "security"},
	{day("2026-07-13"), "The beta opens to everyone", "Apple approves the external TestFlight group, and the first testers from outside the team arrive.", "2a20be96-8b30-4717-8191-1ce62dac7f83", ""},
	{day("2026-07-14"), "Writing gets rich", "CommonMark lands on the web, Mac and iPhone: bold, italics, quotes and code in every composer, the same everywhere.", "53cfffdd-5431-4d08-82e8-915fa7b7c209", ""},
}

type milestonesView struct {
	Items []milestone
	First time.Time
}

func (s *Server) milestonesPage(w http.ResponseWriter, r *http.Request) {
	v := milestonesView{First: milestones[0].Date}
	for i := len(milestones) - 1; i >= 0; i-- {
		v.Items = append(v.Items, milestones[i])
	}
	s.render(w, http.StatusOK, "milestones", "Milestones, Eleven status", "milestones", v)
}

// ---- roadmap ------------------------------------------------------------------

type track struct {
	Title, Detail, Body string
	State               string // live, building, next, later
	Word                string
}

type roadmapView struct {
	Reviewed       time.Time
	Tracks, After  []track
	Building, Live int
}

func (s *Server) roadmapPage(w http.ResponseWriter, r *http.Request) {
	v := roadmapView{Reviewed: day("2026-07-20"), Tracks: roadmapTracks, After: roadmapAfter}
	for _, t := range roadmapTracks {
		switch t.State {
		case "building":
			v.Building++
		case "live":
			v.Live++
		}
	}
	s.render(w, http.StatusOK, "roadmap", "Roadmap, Eleven status", "roadmap", v)
}

var roadmapTracks = []track{
	{"Getting started", "First run, rebuilt to be the best anyone has used.", "Every confusing hop and dead end removed: a clean path from hearing of Eleven to talking to your people. Setting up a space, joining one, and inviting the people who are not here yet should each feel obvious.", "building", "Building now"},
	{"Signing in, and never losing your account", "The front door knows you, and the safety net always holds.", "Sign in the way that suits you, with a passkey, or with Apple, Google, Microsoft or email, and pick up on a new device without ceremony. Most of this is live; the rest is finishing the doors and making recovery foolproof, so a lost phone is never a lost history.", "building", "Building now"},
	{"Solid on Mac and iPhone", "The native apps reach the web's polish.", "Search, formatting, photos, unread markers and mentions, the everyday things, working the same everywhere with the rough edges smoothed. The apps are where most people live, so they are held to the same bar as the web.", "building", "Building now"},
	{"A fair way to pay", "Subscriptions are live; V1 makes them quietly excellent.", "Paid plans, upgrading, managing and cancelling all work today. The V1 work is finesse: the upgrade prompt shows up exactly when a limit is felt and stays invisible otherwise, prices read as fair (the economics are public so you can check), and nothing ever fails silently.", "live", "Live, being refined"},
	{"Apps, bots and integrations", "Powerful extras that ship switched off.", "Mini-apps, member-built apps, scheduled bots, GIFs, and connections to tools like GitHub. Real and useful, but not everyone wants them in the way, so they ship turned off and you switch them on per space with a slash command.", "next", "Opt in"},
	{"Bringing your team over", "Move a Slack workspace in, history and all.", "An importer that carries your conversations across, so switching does not mean starting from an empty room. Opt in, like the rest of the extras.", "next", "Opt in"},
	{"Run it yourself", "Host Eleven on your own machine, available now.", "One command sets up your own server, on Linux, Intel or ARM, with an honest guide to what it takes. Still ahead is letting people who host offer that capacity to others.", "live", "Live"},
	{"Trust you can check", "The promises kept, and kept in the open.", "You can already check that your space has not been quietly tampered with: every message is committed to a signed, append-only record, and your app checks that chain and raises a flag if anything forks, on the web, Mac and iPhone. Alongside it come accessibility to WCAG 2.2 AA on every surface, moderation tools for the people who run spaces, and the ledgers on this site.", "building", "Ongoing"},
}

var roadmapAfter = []track{
	{"Resilience at scale", "", "Your space's files spread across independent storage providers, so no single operator, us included, is ever a single point of failure. The groundwork is being laid quietly.", "later", "After V1"},
	{"A network of independent hosts", "", "Self-hosting is already here. The next step is a way for the people who run Eleven to offer that capacity to others, so hosting becomes an open network of providers, not a single operator.", "later", "After V1"},
	{"Provable to anyone, not just members", "", "Members can already check their own space's record. The next step opens that to outside witnesses, through a public log anyone can sample, so the promise holds even for people who are not in the room.", "later", "After V1"},
}
