package messenger

import (
	"encoding/json"
	"net/http"
	"testing"
)

// 🤖 A link made again for someone who hasn't used theirs (setInviteGives), and
// what's left of the links they didn't use (inviteuse.go).

func TestALinkMadeAgainGivesWhatTheLastOneDid(t *testing.T) {
	ts, srv := newTestServer(t)
	anaTok, ana, _ := joinedMember(t, srv, "Ana")
	benTok, ben, _ := joinedMember(t, srv, "Ben")
	srv.db.setUserRole(ana, "admin")
	srv.db.setUserRole(ben, "admin")
	if _, err := srv.db.sql.Exec("INSERT INTO tiers(id, name, created_at) VALUES('coaches', 'Coaches', 1)"); err != nil {
		t.Fatal(err)
	}
	make := func(tok, id, more string) string {
		t.Helper()
		code, out := callAs(t, tok, ts.URL+"/api/admin/key-invites", `{"id":"`+id+`","claim_hash":"`+testClaimHash+`"`+more+`}`)
		if code != 200 {
			t.Fatalf("%s: %d %v", id, code, out)
		}
		return out["user_id"].(string)
	}
	jo := make(anaTok, "jo-1", `,"grants_admin":true,"tier_id":"coaches"`)
	make(benTok, "jo-2", `,"user_id":"`+jo+`"`) // as the People page asks for it
	kit := make(anaTok, "kit-1", "")
	make(benTok, "kit-2", `,"user_id":"`+kit+`"`)
	if ki, _, _ := srv.db.getKeyInvite("jo-2"); !ki.GrantsAdmin || ki.TierID != "coaches" {
		t.Errorf("made again: admin %v, level %q", ki.GrantsAdmin, ki.TierID)
	}
	if ki, _, _ := srv.db.getKeyInvite("kit-2"); ki.GrantsAdmin || ki.TierID != "" {
		t.Errorf("an ordinary one made again gives admin %v, level %q", ki.GrantsAdmin, ki.TierID)
	}

	// Ben has the new link, so it ends with Ben, not with Ana.
	if code, out := callAs(t, anaTok, ts.URL+"/api/admin/users/"+ben+"/role", `{"role":"member"}`); code != 200 {
		t.Fatalf("%d %v", code, out)
	}
	for id, want := range map[string]bool{"jo-1": true, "jo-2": false} {
		if ki, _, _ := srv.db.getKeyInvite(id); ki.GrantsAdmin != want {
			t.Errorf("with Ben undone, %s makes an admin: %v", id, ki.GrantsAdmin)
		}
	}
	make(anaTok, "jo-3", `,"user_id":"`+jo+`"`)
	if _, ok, err := srv.db.claimKeyInvite("jo-3", "", "", testClaimSecret); !ok || err != nil {
		t.Fatalf("couldn't join with the new link: %v %v", ok, err)
	}
	if srv.db.userRole(jo) != "admin" || !srv.db.tierMember("coaches", jo) {
		t.Errorf("joined as %s, in the level: %v", srv.db.userRole(jo), srv.db.tierMember("coaches", jo))
	}
}

func TestAMembersInviteMadeAgainKeepsItsLevel(t *testing.T) {
	ts, srv := newTestServer(t)
	anaTok, ana, _ := joinedMember(t, srv, "Ana")
	srv.db.setUserRole(ana, "admin")
	srv.db.sql.Exec("INSERT INTO tiers(id, name, created_at) VALUES('coaches', 'Coaches', 1)")
	thread, _, err := srv.db.createUserInvite(ana, "jo-1", "name", "boot", "self", testClaimHash, 0)
	if err != nil {
		t.Fatal(err)
	}
	srv.db.setInviteTier("jo-1", "coaches")
	if code, out := callAs(t, "", ts.URL+"/api/invites", `{"token":"`+anaTok+`","id":"jo-2","wrapped":"boot2","claim_hash":"`+testClaimHash+`","thread_id":"`+thread+`"}`); code != 200 {
		t.Fatalf("%d %v", code, out)
	}
	if ki, _, _ := srv.db.getKeyInvite("jo-2"); ki.TierID != "coaches" || ki.GrantsAdmin {
		t.Errorf("level %q, admin %v", ki.TierID, ki.GrantsAdmin)
	}
}

// Whoever has a link that wasn't used mustn't get in as the person who came in
// by the other one, or become an admin with it.
func TestTheOtherLinkEndsWhenOneIsUsed(t *testing.T) {
	for _, how := range []string{"joined", "adopted"} {
		t.Run(how, func(t *testing.T) {
			ts, srv := newTestServer(t)
			anaTok, ana, _ := joinedMember(t, srv, "Ana")
			benTok, ben, _ := joinedMember(t, srv, "Ben")
			finTok, fin, _ := joinedMember(t, srv, "Fin")
			srv.db.setUserRole(ana, "admin")
			_, out := callAs(t, anaTok, ts.URL+"/api/admin/key-invites", `{"id":"one","claim_hash":"`+testClaimHash+`","grants_admin":true}`)
			jo := out["user_id"].(string)
			callAs(t, anaTok, ts.URL+"/api/admin/key-invites", `{"id":"two","user_id":"`+jo+`","claim_hash":"`+testClaimHash+`"}`)
			adopt := func(tok, id string) int {
				code, _ := callAs(t, "", ts.URL+"/api/key-invite/"+id+"/adopt", `{"token":"`+tok+`","claim_secret":"`+testClaimSecret+`"}`)
				return code
			}
			if how == "joined" {
				if _, ok, _ := srv.db.claimKeyInvite("two", "", "", testClaimSecret); !ok {
					t.Fatal("couldn't join")
				}
				if _, seen := callGet(t, ts.URL+"/api/key-invite/one"); seen["ok"] != false {
					t.Errorf("the other link still looks good: %v", seen)
				}
				if _, ok, _ := srv.db.claimKeyInvite("one", "", "", testClaimSecret); ok {
					t.Error("the other link let someone in as them")
				}
			} else if code := adopt(benTok, "two"); code != 200 || srv.db.userRole(ben) != "admin" {
				t.Fatalf("a member couldn't use it: %d", code)
			}
			adopt(finTok, "one")
			if srv.db.userRole(fin) == "admin" {
				t.Error("the other link made a second person an admin")
			}
		})
	}
}

func callGet(t *testing.T, url string) (int, map[string]any) {
	t.Helper()
	resp, err := http.Get(url)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var out map[string]any
	json.NewDecoder(resp.Body).Decode(&out)
	return resp.StatusCode, out
}

// A bot's invite may be made again after it has connected: its operator does
// that when it loses its session.
func TestABotsInviteWorksAgain(t *testing.T) {
	_, srv := newTestServer(t)
	bot, _ := srv.db.createUser("Eleven")
	srv.db.setUserAgent(bot)
	for _, id := range []string{"first", "again"} {
		srv.db.createKeyInvite(id, bot, "", testClaimHash, 0)
		if _, ok, err := srv.db.claimKeyInvite(id, "", "", testClaimSecret); !ok || err != nil {
			t.Fatalf("%s: %v %v", id, ok, err)
		}
	}
}
