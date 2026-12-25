package messenger

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"sync"
	"testing"
)

// call posts as whoever holds bearer and returns the status and the answer.
func callAs(t *testing.T, bearer, url, body string) (int, map[string]any) {
	t.Helper()
	req, _ := http.NewRequest("POST", url, strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+bearer)
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Error(err)
		return 0, nil
	}
	defer resp.Body.Close()
	var out map[string]any
	json.NewDecoder(resp.Body).Decode(&out)
	return resp.StatusCode, out
}

func getAs(t *testing.T, bearer, url string) int {
	t.Helper()
	req, _ := http.NewRequest("GET", url, nil)
	req.Header.Set("Authorization", "Bearer "+bearer)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	return resp.StatusCode
}

func auditActions(t *testing.T, srv *Server) []string {
	t.Helper()
	entries, err := srv.db.listAudit(0, 0)
	if err != nil {
		t.Fatal(err)
	}
	var out []string
	for _, e := range entries {
		out = append(out, e.ActorID+" "+e.Action+" "+e.SubjectID)
	}
	return out
}

func TestMakeAndUnmakeAnAdmin(t *testing.T) {
	ts, srv := newTestServer(t)
	anaTok, ana, _ := joinedMember(t, srv, "Ana")
	benTok, ben, _ := joinedMember(t, srv, "Ben")
	srv.db.setUserRole(ana, "admin")
	role := func(uid string) string { return ts.URL + "/api/admin/users/" + uid + "/role" }

	// A member can't make anyone an admin, themselves included.
	if code, _ := callAs(t, benTok, role(ben), `{"role":"admin"}`); code != 401 {
		t.Fatalf("a member made themselves an admin: %d", code)
	}
	// The only admin can't stop being one, not even with the admin token.
	for _, bearer := range []string{anaTok, "admintok"} {
		if code, out := callAs(t, bearer, role(ana), `{"role":"member"}`); code != 409 || out["error"] != "last admin" {
			t.Fatalf("the last admin was undone: %d %v", code, out)
		}
	}
	if code, out := callAs(t, anaTok, role(ben), `{"role":"admin"}`); code != 200 || out["changed"] != true {
		t.Fatalf("make: %d %v", code, out)
	}
	if code := getAs(t, benTok, ts.URL+"/api/admin/reports"); code != 200 {
		t.Fatalf("a new admin can't open Admin: %d", code)
	}
	// Asking twice does nothing the second time.
	if code, out := callAs(t, anaTok, role(ben), `{"role":"admin"}`); code != 200 || out["changed"] != false {
		t.Fatalf("make again: %d %v", code, out)
	}
	if code, _ := callAs(t, anaTok, role(ben), `{"role":"member"}`); code != 200 {
		t.Fatalf("unmake: %d", code)
	}
	// It takes hold on the very next call, with the token they already had.
	if code := getAs(t, benTok, ts.URL+"/api/admin/reports"); code != 401 {
		t.Fatalf("someone who isn't an admin any more opened Admin: %d", code)
	}
	want := ana + " admin.removed " + ben + "," + ana + " admin.added " + ben
	if got := strings.Join(auditActions(t, srv), ","); got != want {
		t.Fatalf("audit log\n got %s\nwant %s", got, want)
	}
	for body, code := range map[string]int{`{"role":"moderator"}`: 400, `{}`: 400, `nope`: 400} {
		if got, _ := callAs(t, anaTok, role(ben), body); got != code {
			t.Fatalf("%s: want %d, got %d", body, code, got)
		}
	}
	if code, _ := callAs(t, anaTok, role("nobody"), `{"role":"admin"}`); code != 404 {
		t.Fatalf("an unknown person: %d", code)
	}
}

func TestOnlyPeopleWhoHaveJoinedCanBeAdmins(t *testing.T) {
	ts, srv := newTestServer(t)
	invited, _ := srv.db.createUser("")
	srv.db.createKeyInvite("inv", invited, "", testClaimHash, 0)
	_, bot, _ := joinedMember(t, srv, "Chef")
	srv.db.setUserAgent(bot)
	for uid, want := range map[string]int{invited: 409, bot: 400} {
		if code, _ := callAs(t, "admintok", ts.URL+"/api/admin/users/"+uid+"/role", `{"role":"admin"}`); code != want {
			t.Errorf("want %d, got %d", want, code)
		}
		if srv.db.userRole(uid) == "admin" {
			t.Error("they're an admin anyway")
		}
	}
	if got := auditActions(t, srv); len(got) != 0 {
		t.Errorf("refusals were logged as done: %v", got)
	}
}

// Two admins act on each other at the same moment, in every combination of
// ways to end an admin. Whichever comes second must find it can't.
func TestThereIsAlwaysAnAdminLeft(t *testing.T) {
	ts, srv := newTestServer(t)
	ways := []struct{ name, path, body string }{
		{"role", "/role", `{"role":"member"}`},
		{"remove", "/remove", `{"member":true}`},
		{"ban", "/ban", `{}`},
	}
	for _, a := range ways {
		for _, b := range ways {
			t.Run(a.name+" and "+b.name, func(t *testing.T) {
				for i := 0; i < 12; i++ {
					srv.db.sql.Exec("UPDATE users SET role = 'member'")
					tok1, uid1, _ := joinedMember(t, srv, fmt.Sprint("One", a.name, b.name, i))
					tok2, uid2, _ := joinedMember(t, srv, fmt.Sprint("Two", a.name, b.name, i))
					srv.db.setUserRole(uid1, "admin")
					srv.db.setUserRole(uid2, "admin")
					var wg sync.WaitGroup
					var codes [2]int
					start := make(chan struct{})
					wg.Add(2)
					go func() {
						defer wg.Done()
						<-start
						codes[0], _ = callAs(t, tok1, ts.URL+"/api/admin/users/"+uid2+a.path, a.body)
					}()
					go func() {
						defer wg.Done()
						<-start
						codes[1], _ = callAs(t, tok2, ts.URL+"/api/admin/users/"+uid1+b.path, b.body)
					}()
					close(start)
					wg.Wait()
					if n := srv.db.adminCount(); n != 1 {
						t.Fatalf("%d admins left, answers %v", n, codes)
					}
					if (codes[0] == 200) == (codes[1] == 200) {
						t.Fatalf("exactly one should have worked: %v", codes)
					}
				}
			})
		}
	}
}

// With three admins the count alone wouldn't stop it: someone who has just
// lost the role mustn't be able to take it from someone else.
func TestAnUnmadeAdminCantUndoAnother(t *testing.T) {
	_, srv := newTestServer(t)
	var ids []string
	for _, n := range []string{"Ana", "Ben", "Cat"} {
		_, uid, _ := joinedMember(t, srv, n)
		srv.db.setUserRole(uid, "admin")
		ids = append(ids, uid)
	}
	if _, err := srv.db.changeRole(ids[0], ids[1], false); err != nil {
		t.Fatal(err)
	}
	// Ben's request got past requireAdmin before Ana's went through.
	if _, err := srv.db.changeRole(ids[1], ids[0], false); err != errNotAdmin {
		t.Fatalf("want errNotAdmin, got %v", err)
	}
	if err := srv.db.setInviteGrantsAdmin("x", ids[1]); err != nil {
		t.Fatal(err)
	}
}

// An admin invite is only as good as its maker: otherwise someone could make
// one, be undone, and use it to come straight back.
func TestAdminInvitesEndWithTheirMaker(t *testing.T) {
	for _, how := range []struct{ name, path, body string }{
		{"undone", "/role", `{"role":"member"}`},
		{"removed", "/remove", `{"member":true}`},
	} {
		t.Run(how.name, func(t *testing.T) {
			ts, srv := newTestServer(t)
			anaTok, ana, _ := joinedMember(t, srv, "Ana")
			benTok, ben, _ := joinedMember(t, srv, "Ben")
			srv.db.setUserRole(ana, "admin")
			srv.db.setUserRole(ben, "admin")
			for tok, id := range map[string]string{anaTok: "by-ana", benTok: "by-ben", "admintok": "by-token"} {
				if code, out := callAs(t, tok, ts.URL+"/api/admin/key-invites", `{"id":"`+id+`","claim_hash":"`+testClaimHash+`","grants_admin":true}`); code != 200 {
					t.Fatalf("%s: %d %v", id, code, out)
				}
			}
			// One from before invites remembered who made them.
			old, _ := srv.db.createUser("")
			srv.db.createKeyInvite("old", old, "", testClaimHash, 0)
			srv.db.sql.Exec("UPDATE key_invites SET grants_admin = 1 WHERE id = 'old'")

			if code, out := callAs(t, anaTok, ts.URL+"/api/admin/users/"+ben+how.path, how.body); code != 200 {
				t.Fatalf("%d %v", code, out)
			}
			for id, want := range map[string]bool{"by-ana": true, "by-token": true, "by-ben": false, "old": false} {
				if ki, found, _ := srv.db.getKeyInvite(id); !found || ki.GrantsAdmin != want {
					t.Errorf("%s: found %v, makes an admin %v, want %v", id, found, ki.GrantsAdmin, want)
				}
			}
			// The person it was meant for can still join, as a member.
			if _, ok, err := srv.db.claimKeyInvite("by-ben", "", "", testClaimSecret); !ok || err != nil {
				t.Errorf("the invite stopped working altogether: %v %v", ok, err)
			}
			if n := srv.db.adminCount(); n != 1 {
				t.Errorf("%d admins, want 1", n)
			}
			if how.name == "undone" {
				if code, _ := callAs(t, "", ts.URL+"/api/key-invite/by-ben/adopt", `{"token":"`+benTok+`","claim_secret":"`+testClaimSecret+`"}`); code == 200 {
					t.Error("they made themselves an admin again")
				}
			}
		})
	}
}

// A page that hasn't heard about the change still seals a copy to the person
// who was an admin. The report must arrive, and that copy mustn't be kept.
func TestAReportSurvivesAStaleListOfAdmins(t *testing.T) {
	ts, srv := newTestServer(t)
	_, ana, _ := joinedMember(t, srv, "Ana")
	benTok, ben, _ := joinedMember(t, srv, "Ben")
	danTok, _, _ := joinedMember(t, srv, "Dan")
	_, finn, _ := joinedMember(t, srv, "Finn")
	srv.db.setUserRole(ana, "admin")
	report := func(blobs string) (int, map[string]any) {
		return callAs(t, "", ts.URL+"/api/reports", `{"token":"`+danTok+`","reported_id":"`+finn+`","blobs":[`+blobs+`]}`)
	}
	forAna, forBen := `{"admin_id":"`+ana+`","blob":"a"}`, `{"admin_id":"`+ben+`","blob":"b"}`
	if code, out := report(forAna + "," + forBen); code != 200 {
		t.Fatalf("the report was lost: %d %v", code, out)
	}
	if code, _ := report(forBen); code != 400 {
		t.Fatalf("a report no admin can read was taken: %d", code)
	}
	var n int
	srv.db.sql.QueryRow("SELECT COUNT(*) FROM report_blobs WHERE admin_id = ?", ben).Scan(&n)
	if n != 0 {
		t.Fatal("a copy was kept for someone who isn't an admin")
	}
	if code := getAs(t, benTok, ts.URL+"/api/admin/reports"); code != 401 {
		t.Fatalf("reports: %d", code)
	}
}
