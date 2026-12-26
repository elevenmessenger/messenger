package messenger

import (
	"encoding/json"
	"strings"
	"testing"
)

// 🤖 Who is told whose public key, so that a level's key reaches everyone in it.
func TestOnlySomeoneWithTheLevelsKeySeesWhoNeedsIt(t *testing.T) {
	ts, srv := newTestServer(t)
	adminTok, admin, _ := joinedMember(t, srv, "Root")
	if err := srv.db.setUserRole(admin, "admin"); err != nil {
		t.Fatal(err)
	}
	benTok, ben, _ := joinedMember(t, srv, "Ben")
	calTok, cal, _ := joinedMember(t, srv, "Cal")
	dotTok, dot, _ := joinedMember(t, srv, "Dot")
	level, err := srv.db.createTier("Coaches")
	if err != nil {
		t.Fatal(err)
	}
	invited, err := srv.db.createUser("") // hasn't joined, so has no key
	if err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{ben, cal, invited} {
		if err := srv.db.assignTier(level, id, "admin"); err != nil {
			t.Fatal(err)
		}
	}
	// needs is what one person is told, and the whole of what was said.
	needs := func(tok string) (map[string]string, string) {
		t.Helper()
		code, out := callGet(t, ts.URL+"/api/tiers?token="+tok)
		if code != 200 {
			t.Fatalf("tiers: %d", code)
		}
		said, _ := json.Marshal(out)
		var got struct {
			Tiers []struct {
				Needs map[string]string `json:"needs"`
			} `json:"tiers"`
		}
		if err := json.Unmarshal(said, &got); err != nil || len(got.Tiers) != 1 {
			t.Fatalf("%v: %s", err, said)
		}
		return got.Tiers[0].Needs, string(said)
	}
	nobody := func(when string, toks ...string) {
		t.Helper()
		for _, tok := range toks {
			if n, said := needs(tok); len(n) != 0 || strings.Contains(said, "pub-") {
				t.Errorf("%s: %s", when, said)
			}
		}
	}

	nobody("before there is a key", adminTok, benTok, calTok, dotTok)
	if err := srv.db.mintTierKeys(level, []ThreadMemberKey{{UserID: ben, Wrapped: "w"}}); err != nil {
		t.Fatal(err)
	}
	n, said := needs(benTok)
	if len(n) != 1 || n[cal] != "pub-Cal" {
		t.Errorf("Ben has a copy, Cal needs one: %v", n)
	}
	for _, name := range []string{"Cal", "Dot", "Root"} {
		if strings.Contains(strings.ReplaceAll(said, "pub-"+name, ""), name) {
			t.Errorf("a name was said: %s", said)
		}
	}
	nobody("no copy, not in it, or only an admin", adminTok, calTok, dotTok)

	if err := srv.db.grantTierKey(level, cal, "w"); err != nil {
		t.Fatal(err)
	}
	nobody("everyone has it", adminTok, benTok, calTok, dotTok)

	// Put in later, and taken out again.
	if err := srv.db.assignTier(level, dot, "admin"); err != nil {
		t.Fatal(err)
	}
	if n, _ := needs(calTok); len(n) != 1 || n[dot] != "pub-Dot" {
		t.Errorf("Dot needs one: %v", n)
	}
	if err := srv.db.unassignTier(level, dot); err != nil {
		t.Fatal(err)
	}
	nobody("Dot is out", adminTok, benTok, calTok, dotTok)
}
