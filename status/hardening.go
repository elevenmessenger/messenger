package main

// 🤖 The hardening probe: does anything answer on port 22 of a fleet box
// from the public internet?
//
// The rule (CLAUDE.md, "Fleet boxes") is that operator SSH rides the
// WireGuard tunnel and the public firewall opens only 80, 443 and the
// WireGuard port. This checks that from outside: one TCP connect per box,
// and if it is accepted, a read of the first line the server sends, to tell
// "SSH answers" from "something else answers". It never logs in and never
// sends a byte. The box list (label=address) is plain config,
// LCHAT_STATUS_BOXES; only labels and yes/no results are published, never
// an address or a version string.
//
// The box self-reports the old publisher carried (root login, password auth,
// automatic updates) came from a shell on the box itself; they stay in the
// archive (posture/*.json) as of their date and are shown beside the probe.

import (
	"bufio"
	"context"
	"encoding/json"
	"net"
	"strings"
	"sync"
	"time"
)

type box struct{ Label, Addr string }

func parseBoxes(s string) []box {
	var out []box
	for _, part := range strings.Split(s, ",") {
		label, addr, ok := strings.Cut(strings.TrimSpace(part), "=")
		if !ok || label == "" || addr == "" {
			continue
		}
		if !strings.Contains(addr, ":") || strings.Count(addr, ":") > 1 && !strings.HasPrefix(addr, "[") {
			addr = net.JoinHostPort(strings.Trim(addr, "[]"), "22")
		}
		out = append(out, box{Label: label, Addr: addr})
	}
	return out
}

// probe22 reports whether addr accepts a connection, and whether what
// answers says it is SSH.
func probe22(ctx context.Context, addr string) (open bool, ssh bool) {
	d := net.Dialer{Timeout: 5 * time.Second}
	c, err := d.DialContext(ctx, "tcp", addr)
	if err != nil {
		return false, false
	}
	defer c.Close()
	_ = c.SetReadDeadline(time.Now().Add(4 * time.Second))
	line, _ := bufio.NewReaderSize(c, 256).ReadString('\n')
	return true, strings.HasPrefix(line, "SSH-")
}

func (s *Server) runHardening(ctx context.Context) {
	boxes := parseBoxes(s.cfg.boxes)
	var wg sync.WaitGroup
	now := s.now().Unix()
	for _, b := range boxes {
		wg.Add(1)
		go func(b box) {
			defer wg.Done()
			open, ssh := probe22(ctx, b.Addr)
			banner := ""
			if ssh {
				banner = "ssh"
			}
			_, _ = s.db.sql.Exec(`INSERT INTO hardening(label,ts,open,banner) VALUES(?,?,?,?)
				ON CONFLICT(label) DO UPDATE SET ts=excluded.ts, open=excluded.open, banner=excluded.banner`, b.Label, now, open, banner)
		}(b)
	}
	wg.Wait()
	// A box taken out of the list leaves the page with it.
	labels := []any{}
	ph := []string{}
	for _, b := range boxes {
		labels = append(labels, b.Label)
		ph = append(ph, "?")
	}
	if len(labels) > 0 {
		_, _ = s.db.sql.Exec(`DELETE FROM hardening WHERE label NOT IN (`+strings.Join(ph, ",")+`)`, labels...)
	} else {
		_, _ = s.db.sql.Exec(`DELETE FROM hardening`)
	}
}

// hardBox is one server as the hardening page and hardening.json see it:
// the outside :22 probe, plus the box's own last self-report from the
// archive (posture/<label>.json), as of its date.
type hardBox struct {
	Label, Region string
	Checked       time.Time
	Open, SSH     bool
	RootLogin     string
	PasswordAuth  string
	AutoUpdates   string
	Wireguard     string
	Firewall      *bool
	PostureAsOf   time.Time
	HasPosture    bool
}

// Exposed is the only state the probe is confident about: something
// accepted the connection and introduced itself as SSH.
func (b hardBox) Exposed() bool { return b.Open && b.SSH }

func (b hardBox) Detail() string {
	switch {
	case b.Exposed():
		return "SSH answers on port 22 from the public internet"
	case b.Open:
		return "something answers on port 22, but not SSH"
	}
	return "port 22 is closed to the public internet"
}

func (s *Server) hardBoxes() []hardBox {
	// Read the rows first, then the archive: one connection, so nothing may
	// query while a result set is still open.
	var out []hardBox
	rows, err := s.db.sql.Query(`SELECT label, ts, open, banner FROM hardening ORDER BY label`)
	if err == nil {
		for rows.Next() {
			var b hardBox
			var ts int64
			var banner string
			if rows.Scan(&b.Label, &ts, &b.Open, &banner) == nil {
				b.Checked, b.SSH = time.Unix(ts, 0).UTC(), banner == "ssh"
				out = append(out, b)
			}
		}
		rows.Close()
	}
	for i := range out {
		raw, ok := s.db.archiveBytes("posture/" + out[i].Label + ".json")
		if !ok {
			continue
		}
		var pj struct {
			Region       string `json:"region"`
			RootLogin    string `json:"root_login"`
			PasswordAuth string `json:"password_auth"`
			AutoUpdates  string `json:"auto_updates"`
			Wireguard    string `json:"wireguard"`
			Firewall     *bool  `json:"firewall_active"`
			Generated    string `json:"generated"`
		}
		if json.Unmarshal(raw, &pj) != nil {
			continue
		}
		b := &out[i]
		b.Region, b.RootLogin, b.PasswordAuth, b.AutoUpdates, b.Wireguard, b.Firewall = pj.Region, pj.RootLogin, pj.PasswordAuth, pj.AutoUpdates, pj.Wireguard, pj.Firewall
		b.PostureAsOf, _ = time.Parse(time.RFC3339, pj.Generated)
		b.HasPosture = true
	}
	return out
}

// hardeningJSON is hardening.json, in the shape the old box publisher
// wrote, so anything that read the old feed still can.
func (s *Server) hardeningJSON() []byte {
	type boxOut struct {
		Label             string `json:"label"`
		Region            string `json:"region,omitempty"`
		SSHInternetFacing bool   `json:"ssh_internet_facing"`
		Detail            string `json:"detail"`
		Source            string `json:"source"`
		Checked           string `json:"checked"`
		RootLogin         string `json:"root_login,omitempty"`
		PasswordAuth      string `json:"password_auth,omitempty"`
		AutoUpdates       string `json:"auto_updates,omitempty"`
		Wireguard         string `json:"wireguard,omitempty"`
		Firewall          *bool  `json:"firewall_active,omitempty"`
		PostureAsOf       string `json:"posture_as_of,omitempty"`
	}
	doc := struct {
		Generated string   `json:"generated"`
		Boxes     []boxOut `json:"boxes"`
	}{Generated: s.now().UTC().Format(time.RFC3339), Boxes: []boxOut{}}
	for _, b := range s.hardBoxes() {
		o := boxOut{Label: b.Label, Region: b.Region, SSHInternetFacing: b.Exposed(), Detail: b.Detail(), Source: "probe",
			Checked: b.Checked.Format(time.RFC3339), RootLogin: b.RootLogin, PasswordAuth: b.PasswordAuth,
			AutoUpdates: b.AutoUpdates, Wireguard: b.Wireguard, Firewall: b.Firewall}
		if b.HasPosture && !b.PostureAsOf.IsZero() {
			o.PostureAsOf = b.PostureAsOf.UTC().Format(time.RFC3339)
		}
		doc.Boxes = append(doc.Boxes, o)
	}
	out, _ := json.MarshalIndent(doc, "", "  ")
	return out
}
