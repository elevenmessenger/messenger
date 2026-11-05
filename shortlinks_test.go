package main

// 🤖 Short invite links (shortlinks.go, the redirector in linkscmd.go,
// docs/short-links.md), pinned to test/invite-links.vectors.json — the same
// file invite.js and LChatCore run.

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

type inviteLinkVectors struct {
	Apexes    []string `json:"apexes"`
	ShortBase []struct {
		Origin string `json:"origin"`
		Base   string `json:"base"`
	} `json:"short_base"`
	Parse []struct {
		Link    string `json:"link"`
		Origin  string `json:"origin"`
		JoinURL string `json:"join_url"`
		Short   bool   `json:"short"`
		Invalid bool   `json:"invalid"`
	} `json:"parse"`
}

func loadInviteLinkVectors(t *testing.T) inviteLinkVectors {
	t.Helper()
	raw, err := os.ReadFile("test/invite-links.vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var v inviteLinkVectors
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	return v
}

func TestShortInviteBaseVectors(t *testing.T) {
	v := loadInviteLinkVectors(t)
	if !slices.Equal(v.Apexes, shortLinkApexes) {
		t.Fatalf("shortLinkApexes = %v, vectors say %v", shortLinkApexes, v.Apexes)
	}
	for _, c := range v.ShortBase {
		if got := shortInviteBase(c.Origin); got != c.Base {
			t.Errorf("shortInviteBase(%q) = %q, want %q", c.Origin, got, c.Base)
		}
	}
}

// Every short vector the clients expand must be exactly what the redirector
// does — same space, same join path — and every refused path must not
// redirect anywhere.
func TestShortInviteRedirectMatchesVectors(t *testing.T) {
	v := loadInviteLinkVectors(t)
	ts := newTestLinksServer(t)
	for _, c := range v.Parse {
		u, err := url.Parse(strings.TrimSpace(c.Link))
		if err != nil || u.Port() != "" || u.Scheme != "https" || !slices.Contains(shortLinkApexes, u.Host) {
			continue // not addressed to the apex: nothing for the redirector to decide
		}
		req, _ := http.NewRequest("GET", ts.URL+u.EscapedPath(), nil)
		req.Host = u.Host // what a browser following the link sends
		resp, err := noRedirectClient().Do(req)
		if err != nil {
			t.Fatalf("GET %s: %v", c.Link, err)
		}
		resp.Body.Close()
		loc := resp.Header.Get("Location")
		switch {
		case c.Short && !c.Invalid:
			want := strings.SplitN(c.JoinURL, "#", 2)[0]
			if resp.StatusCode != http.StatusFound || loc != want {
				t.Errorf("%s: status=%d Location=%q, want 302 %q", c.Link, resp.StatusCode, loc, want)
			}
		case shortLinkLabelRe.MatchString(strings.TrimPrefix(u.EscapedPath(), "/")):
			// Refused only for its fragment (missing, empty, unprefixed) — which
			// the redirector never sees, by design. The join page says why.
		case strings.Contains(loc, "/join/"):
			t.Errorf("%s: redirected to a join page (%q) for a link the clients refuse", c.Link, loc)
		}
	}
}

func TestShortInviteRedirectNeverCarriesAFragmentOrLeavesTheApex(t *testing.T) {
	ts := newTestLinksServer(t)
	for _, host := range []string{"11ch.at", "dev.11ch.at"} {
		req, _ := http.NewRequest("GET", ts.URL+"/cnz", nil)
		req.Host = host
		resp, err := noRedirectClient().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		loc := resp.Header.Get("Location")
		if loc != "https://cnz."+host+"/join/join" {
			t.Fatalf("Location = %q", loc)
		}
		// No fragment in Location: the browser re-attaches the link's own
		// (the secret), which therefore never reaches this service.
		if strings.Contains(loc, "#") {
			t.Fatalf("Location carries a fragment: %q", loc)
		}
		if resp.Header.Get("Cache-Control") != "no-store" || resp.Header.Get("Referrer-Policy") != "no-referrer" {
			t.Fatalf("headers = %v", resp.Header)
		}
	}
}

func TestShortInviteRedirectRefusesNonLabelsWithAFriendlyPage(t *testing.T) {
	ts := newTestLinksServer(t)
	for _, path := range []string{"/ab", "/CNZ", "/cnz.evil.com", "/%2F%2Fevil.com", "/cnz-x", "/favicon.ico"} {
		req, _ := http.NewRequest("GET", ts.URL+path, nil)
		req.Host = "11ch.at"
		resp, err := noRedirectClient().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		body, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		if resp.StatusCode != http.StatusNotFound || resp.Header.Get("Location") != "" {
			t.Errorf("%s: status=%d Location=%q, want a 404 page", path, resp.StatusCode, resp.Header.Get("Location"))
		}
		if !strings.Contains(string(body), "This link doesn't lead anywhere") {
			t.Errorf("%s: not the friendly page", path)
		}
		if strings.Contains(string(body), strings.TrimPrefix(path, "/")) && path != "/ab" {
			t.Errorf("%s: the page echoes the request", path)
		}
	}
}

func TestShortLinkCapabilityDocument(t *testing.T) {
	ts := newTestLinksServer(t)
	resp, err := http.Get(ts.URL + shortLinkCapabilityPath)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var v struct {
		Invites int `json:"invites"`
	}
	if resp.StatusCode != http.StatusOK || json.NewDecoder(resp.Body).Decode(&v) != nil || v.Invites != 1 {
		t.Fatalf("status=%d invites=%d", resp.StatusCode, v.Invites)
	}
}

func TestShortLinkGate(t *testing.T) {
	var probes atomic.Int32
	live := atomic.Bool{}
	g := newShortLinkGate(func(apex string) bool {
		probes.Add(1)
		if apex != "11ch.at" && apex != "dev.11ch.at" {
			t.Errorf("probed %q — only compiled apexes may be probed", apex)
		}
		return live.Load()
	})
	// Hosts without a short form never probe.
	for _, h := range []string{"chat.example.com", "test-x.11ch.at", "127.0.0.1:1747", "cnz.11ch.at:8443", "11ch.at"} {
		if g.enabled(h) {
			t.Errorf("enabled(%q) = true", h)
		}
	}
	if probes.Load() != 0 {
		t.Fatalf("probed %d times for hosts with no short form", probes.Load())
	}
	// An apex that doesn't serve short links (yet) → long links.
	if g.enabled("cnz.11ch.at") {
		t.Fatal("enabled before the apex is live")
	}
	// Cached: a second space on the same apex doesn't re-probe.
	if g.enabled("k3m.11ch.at") || probes.Load() != 1 {
		t.Fatalf("probes = %d, want 1 (cached per apex)", probes.Load())
	}
	// The apex goes live. Once the dead entry ages out, the next check serves
	// the stale answer and refreshes behind it; a later check sees "live".
	live.Store(true)
	g.mu.Lock()
	g.entries["11ch.at"] = shortLinkGateEntry{live: false} // checkedAt zero = expired
	g.mu.Unlock()
	if g.enabled("cnz.11ch.at") {
		t.Fatal("a stale answer should be served while the refresh runs")
	}
	deadline := time.Now().Add(2 * time.Second)
	for !g.enabled("cnz.11ch.at") {
		if time.Now().After(deadline) {
			t.Fatal("the background refresh never landed")
		}
		time.Sleep(5 * time.Millisecond)
	}
}

func TestShortLinkGateFirstCheckBlocksForTheAnswer(t *testing.T) {
	g := newShortLinkGate(func(string) bool { return true })
	if !g.enabled("cnz.dev.11ch.at") {
		t.Fatal("the first check should wait for the probe")
	}
	if !g.enabled("CNZ.dev.11ch.at") {
		t.Fatal("hostnames are case-insensitive")
	}
}

// /api/group says short_links only when the gate does.
func TestGetGroupShortLinksFlag(t *testing.T) {
	ts, _ := newTestServer(t)
	old := instanceShortLinks
	t.Cleanup(func() { instanceShortLinks = old })
	instanceShortLinks = newShortLinkGate(func(string) bool { return true })

	get := func(host string) map[string]any {
		req, _ := http.NewRequest("GET", ts.URL+"/api/group", nil)
		req.Host = host
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		var out map[string]any
		json.NewDecoder(resp.Body).Decode(&out)
		return out
	}
	if get("cnz.11ch.at")["short_links"] != true {
		t.Fatal("a sqid space on a live apex should say short_links")
	}
	if _, ok := get("chat.example.com")["short_links"]; ok {
		t.Fatal("a custom domain must not say short_links")
	}
}

func TestShortenSetupLink(t *testing.T) {
	yes := func(string) bool { return true }
	no := func(string) bool { return false }
	const T = "Kp3xR9vQ2mWb7nLc4tYh8A"
	cases := []struct {
		link string
		live func(string) bool
		want string
	}{
		{"https://cnz.11ch.at/join/setup#" + T, yes, "https://11ch.at/cnz#e1." + T},
		{"https://cnz.dev.11ch.at/join/setup#" + T, yes, "https://dev.11ch.at/cnz#e1." + T},
		{"https://cnz.11ch.at/join/setup#" + T, no, "https://cnz.11ch.at/join/setup#" + T},
		{"https://chat.example.com/join/setup#" + T, yes, "https://chat.example.com/join/setup#" + T},
		{"http://127.0.0.1:1747/join/setup#" + T, yes, "http://127.0.0.1:1747/join/setup#" + T},
		{"https://cnz.11ch.at/join/setup", yes, "https://cnz.11ch.at/join/setup"},
	}
	for _, c := range cases {
		if got := shortenSetupLink(c.link, c.live); got != c.want {
			t.Errorf("shortenSetupLink(%q) = %q, want %q", c.link, got, c.want)
		}
	}
}

// The probe reads only the capability document and never follows a
// redirect — an old links service's marketing bounce means "not live".
func TestProbeShortLinkURL(t *testing.T) {
	cases := map[string]http.HandlerFunc{
		"redirect": func(w http.ResponseWriter, r *http.Request) {
			http.Redirect(w, r, "/elsewhere", http.StatusFound)
		},
		"empty": func(w http.ResponseWriter, r *http.Request) { io.WriteString(w, `{}`) },
		"404":   func(w http.ResponseWriter, r *http.Request) { http.NotFound(w, r) },
	}
	for name, h := range cases {
		srv := httptest.NewServer(h)
		if probeShortLinkURL(srv.URL + shortLinkCapabilityPath) {
			t.Errorf("%s: read as live", name)
		}
		srv.Close()
	}
	// The real thing: the links service's own handler.
	ts := newTestLinksServer(t)
	if !probeShortLinkURL(ts.URL + shortLinkCapabilityPath) {
		t.Fatal("the links service's capability document should read as live")
	}
}
