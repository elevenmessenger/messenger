package main

// 🤖 The pages behind the "More" menu, rebuilt in the site's own style
// (Paul, 2026-11-29: "all the status screens under this new style, and not
// link to the old screens"). Each reads data the app already holds: the
// committed files in web/status (economics.json, security.json, ...), the
// archive copy of what elevenbox still publishes (books.json, posture/*),
// or its own tables (the :22 probe). Nothing here builds markup from
// strings: html/template escapes every value.
//
// The old pages' addresses (hardening.html and so on) answer with a 301 to
// these, so a bookmark lands on the new look, never the old one.

import (
	"encoding/json"
	"io/fs"
	"net/http"
	"strings"
	"time"
)

// legacyRedirects maps every old page the old site published to the page
// that replaced it. Any other .html path is answered as not found.
var legacyRedirects = map[string]string{
	"/index.html":     "/",
	"/status.html":    "/",
	"/prompts.html":   "/prompts",
	"/carbon.html":    "/carbon",
	"/ssh.html":       "/access",
	"/hardening.html": "/hardening",
	"/security.html":  "/security",
	"/books.html":     "/books",
	"/economics.html": "/economics",
	"/funding.html":   "/funding",
}

// dataFile reads a published data file: the committed copy in web/status
// first (it changes only by reviewed commit), then the archive.
func (s *Server) dataFile(p string) ([]byte, bool) {
	if b, err := fs.ReadFile(s.web, p); err == nil {
		return b, true
	}
	return s.db.archiveBytes(p)
}

func (s *Server) readData(p string, v any) bool {
	b, ok := s.dataFile(p)
	return ok && json.Unmarshal(b, v) == nil
}

// parseWhen reads the dates the feeds carry: RFC 3339, or a bare day.
func parseWhen(v string) time.Time {
	if t, err := time.Parse(time.RFC3339, v); err == nil {
		return t.UTC()
	}
	if t, err := time.Parse("2006-01-02", v); err == nil {
		return t.UTC()
	}
	return time.Time{}
}

// ---- hardening ------------------------------------------------------------------

type setting struct {
	Name string
	Chip chip
}

type hardRow struct {
	hardBox
	Chip     chip
	Settings []setting
}

type hardeningView struct {
	Lead           leadView
	Boxes          []hardRow
	Exposed, Other int
	Checked        time.Time
	PostureFrom    time.Time
	PostureTo      time.Time
}

// settingChip turns one self-reported value into glyph + word + colour. An
// unreported value is said plainly, never shown as a pass.
func settingChip(key, val string) chip {
	if val == "" || val == "unknown" {
		return chip{"none quiet", "○", "Not reported"}
	}
	good := map[string]string{"root_login": "no", "password_auth": "no", "auto_updates": "active", "wireguard": "up", "firewall": "active"}
	words := map[string][2]string{
		"root_login": {"Off", "On"}, "password_auth": {"Off", "On"},
		"auto_updates": {"On", "Off"}, "wireguard": {"Up", "Down"}, "firewall": {"On", "Off"},
	}
	if val == good[key] {
		return chip{"ok quiet", "✓", words[key][0]}
	}
	if key == "root_login" && val == "prohibit-password" {
		return chip{"warn quiet", "◐", "Key only"}
	}
	return chip{"warn quiet", "◐", words[key][1]}
}

func (s *Server) hardeningPage(w http.ResponseWriter, r *http.Request) {
	var v hardeningView
	for _, b := range s.hardBoxes() {
		row := hardRow{hardBox: b}
		switch {
		case b.Exposed():
			row.Chip = chip{"bad", "✕", "SSH open to the internet"}
			v.Exposed++
		case b.Open:
			row.Chip = chip{"warn", "◐", "Port 22 answers"}
			v.Other++
		default:
			row.Chip = chip{"ok", "✓", "SSH closed to the internet"}
		}
		if b.Checked.After(v.Checked) {
			v.Checked = b.Checked
		}
		if b.HasPosture {
			fw := ""
			if b.Firewall != nil {
				fw = map[bool]string{true: "active", false: "inactive"}[*b.Firewall]
			}
			row.Settings = []setting{
				{"Root login", settingChip("root_login", b.RootLogin)},
				{"Password login", settingChip("password_auth", b.PasswordAuth)},
				{"Automatic updates", settingChip("auto_updates", b.AutoUpdates)},
				{"Admin tunnel", settingChip("wireguard", b.Wireguard)},
				{"Firewall", settingChip("firewall", fw)},
			}
			if v.PostureFrom.IsZero() || b.PostureAsOf.Before(v.PostureFrom) {
				v.PostureFrom = b.PostureAsOf
			}
			if b.PostureAsOf.After(v.PostureTo) {
				v.PostureTo = b.PostureAsOf
			}
		}
		v.Boxes = append(v.Boxes, row)
	}
	n := len(v.Boxes)
	every := map[bool]string{true: "the one server", false: "all " + num(n) + " servers"}[n == 1]
	if n == 2 {
		every = "both servers"
	}
	switch {
	case n == 0:
		v.Lead = leadView{Chip: chip{"none big", "○", "Not reported yet"}, Headline: "No servers are being checked yet.",
			Then: "The check runs every hour once a server is on its list."}
	case v.Exposed > 0:
		v.Lead = leadView{Chip: chip{"bad big", "✕", "Open"}, Headline: "SSH answers from the public internet on " + count(v.Exposed, "server", "servers") + ".",
			Then: "The rule is that administrators reach a server only through the admin tunnel."}
	case v.Other > 0:
		v.Lead = leadView{Chip: chip{"warn big", "◐", "Worth a look"}, Headline: "SSH is closed on " + every + ", but something answers on port 22 of " + count(v.Other, "server", "servers") + ".",
			Then: "It does not introduce itself as SSH, so this site does not call it open."}
	default:
		v.Lead = leadView{Chip: chip{"ok big", "✓", "Locked down"}, Headline: "SSH is closed to the public internet on " + every + ".",
			Then: "Administrators reach a server only through the admin tunnel, so port 22 does not answer anyone else."}
	}
	v.Lead.Checked, v.Lead.HasChecks = v.Checked, !v.Checked.IsZero()
	s.render(w, http.StatusOK, "hardening", "Hardening, Eleven status", "hardening", v)
}

// ---- security -------------------------------------------------------------------

type securityView struct {
	Has      bool
	Chip     chip
	Headline string
	Then     string
	Scanned  time.Time
	Sha      string
	Modules  int
	Open     int
	Old      bool
}

func (s *Server) securityPage(w http.ResponseWriter, r *http.Request) {
	var d struct {
		Generated string `json:"generated_at"`
		Sha       string `json:"scanned_sha"`
		Modules   int    `json:"go_modules"`
		Deps      struct {
			Status string `json:"status"`
			Open   int    `json:"advisories_under_remediation"`
		} `json:"dependencies"`
	}
	v := securityView{Chip: chip{"none big", "○", "Scan not published"}, Headline: "No dependency scan has been published yet.",
		Then: "What is true by design, below, holds either way."}
	if s.readData("security.json", &d) {
		v.Scanned, v.Sha, v.Modules, v.Open = parseWhen(d.Generated), d.Sha, d.Modules, d.Deps.Open
		v.Has = !v.Scanned.IsZero()
		v.Old = v.Has && s.now().Sub(v.Scanned) > 45*24*time.Hour
		switch d.Deps.Status {
		case "clean":
			v.Chip = chip{"ok big", "✓", "No known vulnerabilities"}
			v.Headline = "The last scan found no known vulnerabilities in Eleven's server."
			v.Then = "If our servers are stolen, the thief gets nothing they can read. This page is what is true by design, and how the upkeep looks."
		case "attention":
			v.Chip = chip{"warn big", "◐", "Being fixed"}
			v.Headline = capFirst(count(d.Deps.Open, "known vulnerability is", "known vulnerabilities are")) + " being fixed in Eleven's server."
			v.Then = "Until it is fixed, a finding is published as a count only. Naming an open hole would hand attackers a map."
		}
	}
	s.render(w, http.StatusOK, "security", "Security, Eleven status", "security", v)
}

// ---- shared ---------------------------------------------------------------------

func redirectLegacy(mux *http.ServeMux) {
	for old, now := range legacyRedirects {
		to := now
		mux.HandleFunc("GET "+old, func(w http.ResponseWriter, r *http.Request) {
			http.Redirect(w, r, to, http.StatusMovedPermanently)
		})
	}
}

// notYetRebuilt are the old pages still served as they were while their
// replacements land. It shrinks to nothing.
var notYetRebuilt = map[string]bool{
	"contributors.html": true, "music.html": true, "roadmap.html": true, "milestones.html": true,
	"status.css": true, "status-nav.js": true,
}

// isLegacyPage is an old-style page this site no longer draws: anything
// .html, and the old site's own stylesheet and navigation script.
func isLegacyPage(p string) bool {
	if notYetRebuilt[p] {
		return false
	}
	return strings.HasSuffix(p, ".html") || p == "status.css" || p == "status-nav.js"
}
