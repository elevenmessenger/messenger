package client

import (
	"path/filepath"
	"testing"
)

func TestSplitDBSessionPath(t *testing.T) {
	for _, tc := range []struct {
		in         string
		file, name string
		ok         bool
	}{
		{"/data/bot.eleven.bdr.sidecar.internal.db#Eleven", "/data/bot.eleven.bdr.sidecar.internal.db", "Eleven", true},
		{"/data/x-bot/session.json", "", "", false},
		{"session.json#Eleven", "", "", false}, // not a .db
		{"/data/x.db#", "", "", false},         // no name
		{"#Eleven", "", "", false},
	} {
		f, n, ok := splitDBSessionPath(tc.in)
		if f != tc.file || n != tc.name || ok != tc.ok {
			t.Errorf("split(%q) = %q %q %v", tc.in, f, n, ok)
		}
	}
}

// Two identities share one worker database and round-trip independently; a
// missing row reads as "not provisioned yet", like a missing file.
func TestDBSessionRoundTrip(t *testing.T) {
	db := filepath.Join(t.TempDir(), "bot.eleven.bdr.sidecar.internal.db")
	if s, err := LoadSession(db + "#Eleven"); err != nil || s != nil {
		t.Fatalf("missing row = %v, %v; want nil, nil", s, err)
	}
	claude := &Session{Token: "t1", Name: "Claude", UserPub: "p1", UserPriv: "k1"}
	eleven := &Session{Token: "t2", Name: "Eleven", UserPub: "p2", UserPriv: "k2"}
	if err := claude.Save(db + "#Claude"); err != nil {
		t.Fatal(err)
	}
	if err := eleven.Save(db + "#Eleven"); err != nil {
		t.Fatal(err)
	}
	eleven.Token = "t2b"
	if err := eleven.Save(db + "#Eleven"); err != nil { // upsert
		t.Fatal(err)
	}
	got, err := LoadSession(db + "#Eleven")
	if err != nil || got == nil || got.Token != "t2b" || got.UserPriv != "k2" {
		t.Fatalf("Eleven = %+v, %v", got, err)
	}
	if got, _ := LoadSession(db + "#Claude"); got == nil || got.Token != "t1" {
		t.Fatalf("Claude = %+v", got)
	}
}
