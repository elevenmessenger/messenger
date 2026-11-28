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

// hardeningJSON is the hardening.json the legacy hardening page reads, in
// the shape the old box publisher wrote (web/status/hardening.html).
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
		PostureAsOf       string `json:"posture_as_of,omitempty"`
	}
	doc := struct {
		Generated string   `json:"generated"`
		Boxes     []boxOut `json:"boxes"`
	}{Generated: s.now().UTC().Format(time.RFC3339), Boxes: []boxOut{}}
	// Read the rows first, then the archive: one connection, so nothing may
	// query while a result set is still open.
	type probeRow struct {
		label  string
		ts     int64
		open   bool
		banner string
	}
	var probes []probeRow
	rows, err := s.db.sql.Query(`SELECT label, ts, open, banner FROM hardening ORDER BY label`)
	if err == nil {
		for rows.Next() {
			var p probeRow
			if rows.Scan(&p.label, &p.ts, &p.open, &p.banner) == nil {
				probes = append(probes, p)
			}
		}
		rows.Close()
	}
	for _, p := range probes {
		b := boxOut{Label: p.label, Source: "probe", Checked: time.Unix(p.ts, 0).UTC().Format(time.RFC3339)}
		b.SSHInternetFacing = p.open && p.banner == "ssh"
		switch {
		case b.SSHInternetFacing:
			b.Detail = "SSH answers on port 22 from the public internet"
		case p.open:
			b.Detail = "something answers on port 22, but not SSH"
		default:
			b.Detail = "port 22 is closed to the public internet"
		}
		if raw, ok := s.db.archiveBytes("posture/" + b.Label + ".json"); ok {
			var pj struct {
				Region       string `json:"region"`
				RootLogin    string `json:"root_login"`
				PasswordAuth string `json:"password_auth"`
				AutoUpdates  string `json:"auto_updates"`
				Wireguard    string `json:"wireguard"`
				Generated    string `json:"generated"`
			}
			if json.Unmarshal(raw, &pj) == nil {
				b.Region, b.RootLogin, b.PasswordAuth, b.AutoUpdates, b.Wireguard = pj.Region, pj.RootLogin, pj.PasswordAuth, pj.AutoUpdates, pj.Wireguard
				b.PostureAsOf = pj.Generated
			}
		}
		doc.Boxes = append(doc.Boxes, b)
	}
	out, _ := json.MarshalIndent(doc, "", "  ")
	return out
}
