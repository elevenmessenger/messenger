package client

import (
	"encoding/json"
	"os"
	"slices"
	"testing"
)

func TestParseInviteLink(t *testing.T) {
	cases := []struct {
		link             string
		base, tsec, name string
	}{
		// The minted shape (invite.js buildInviteFragment): e1.<T>, optional ~name.
		{"https://x.11ch.at/join/Paul#e1.abc123", "https://x.11ch.at", "abc123", ""},
		{"https://x.11ch.at/join/Paul#e1.abc123~Ciara%20B", "https://x.11ch.at", "abc123", "Ciara B"},
		// Older links carry a bare T.
		{"https://x.11ch.at/join/Paul#abc123", "https://x.11ch.at", "abc123", ""},
		// Whitespace from a sloppy paste.
		{"  https://x.11ch.at/join/Paul#e1.abc123\n", "https://x.11ch.at", "abc123", ""},
	}
	for _, c := range cases {
		got, err := ParseInviteLink(c.link)
		if err != nil {
			t.Errorf("ParseInviteLink(%q): %v", c.link, err)
			continue
		}
		if got.Base != c.base || got.T != c.tsec || got.Name != c.name {
			t.Errorf("ParseInviteLink(%q) = %+v, want base=%q T=%q name=%q", c.link, got, c.base, c.tsec, c.name)
		}
	}

	for _, bad := range []string{"", "not a link", "https://x.11ch.at/join/Paul", "https://x.11ch.at/join/Paul#e1."} {
		if _, err := ParseInviteLink(bad); err == nil {
			t.Errorf("ParseInviteLink(%q) should fail", bad)
		}
	}
}

// 🤖 The shared invite-link contract (test/invite-links.vectors.json): the same
// file invite.js and LChatCore run, so the CLI joins exactly the links the
// apps do — short ones expanded to their space, everything else refused.
func TestParseInviteLinkVectors(t *testing.T) {
	raw, err := os.ReadFile("../../test/invite-links.vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var v struct {
		Apexes []string `json:"apexes"`
		Parse  []struct {
			Link    string `json:"link"`
			Origin  string `json:"origin"`
			Short   bool   `json:"short"`
			Invalid bool   `json:"invalid"`
		} `json:"parse"`
	}
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(v.Apexes, shortLinkApexes) {
		t.Fatalf("apexes = %v, vectors say %v", shortLinkApexes, v.Apexes)
	}
	for _, c := range v.Parse {
		got, err := ParseInviteLink(c.Link)
		if c.Invalid {
			if err == nil {
				t.Errorf("ParseInviteLink(%q) = %+v, want an error", c.Link, got)
			}
			continue
		}
		if err != nil {
			t.Errorf("ParseInviteLink(%q): %v", c.Link, err)
			continue
		}
		if got.Base != c.Origin || got.Short != c.Short {
			t.Errorf("ParseInviteLink(%q) = %+v, want base=%q short=%v", c.Link, got, c.Origin, c.Short)
		}
	}
}

func TestParseInviteLinkNameSlots(t *testing.T) {
	got, err := ParseInviteLink("https://11ch.at/cnz#e1.abc~Zo%C3%AB%20%7E%20x~k3m7p2qx4f")
	if err != nil || got.T != "abc" || got.Name != "Zoë ~ x" || got.Base != "https://cnz.11ch.at" {
		t.Fatalf("got %+v, %v", got, err)
	}
}
