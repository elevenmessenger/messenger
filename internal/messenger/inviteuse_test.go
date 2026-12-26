package messenger

import (
	"encoding/json"
	"net/http"
	"strings"
	"sync"
	"testing"
)

// 🤖 What's left of the links someone didn't use, and everything that has to
// carry on working around that (inviteuse.go).

type inviteRig struct {
	t   *testing.T
	url string
	srv *Server
}

func newInviteRig(t *testing.T) inviteRig {
	ts, srv := newTestServer(t)
	return inviteRig{t, ts.URL, srv}
}

func (r inviteRig) call(method, path, admin, body string) (int, map[string]any) {
	r.t.Helper()
	req, _ := http.NewRequest(method, r.url+path, strings.NewReader(body))
	if admin != "" {
		req.Header.Set("Authorization", "Bearer "+admin)
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		r.t.Error(err)
		return 0, nil
	}
	defer resp.Body.Close()
	var out map[string]any
	json.NewDecoder(resp.Body).Decode(&out)
	return resp.StatusCode, out
}

// link makes an invite as an admin, for someone new when uid is "", and
// answers with who it's for.
func (r inviteRig) link(id, uid, more string) string {
	r.t.Helper()
	code, out := r.call("POST", "/api/admin/key-invites", "admintok",
		`{"id":"`+id+`","user_id":"`+uid+`","claim_hash":"`+testClaimHash+`"`+more+`}`)
	if code != 200 {
		r.t.Fatalf("making %s: %d %v", id, code, out)
	}
	return out["user_id"].(string)
}

func (r inviteRig) looksGood(id string) bool {
	r.t.Helper()
	_, out := r.call("GET", "/api/key-invite/"+id, "", "")
	return out["ok"] == true
}

// claim opens a link the way a browser does, up to the point of having a token.
func (r inviteRig) claim(id string) string {
	r.t.Helper()
	code, out := r.call("POST", "/api/key-invite/"+id+"/claim", "", `{"wrapped":"w-`+id+`","claim_secret":"`+testClaimSecret+`"}`)
	tok, _ := out["token"].(string)
	if (code == 200) != (tok != "") {
		r.t.Errorf("claiming %s: %d %v", id, code, out)
	}
	return tok
}

func (r inviteRig) adopt(id, token string) int {
	r.t.Helper()
	code, _ := r.call("POST", "/api/key-invite/"+id+"/adopt", "", `{"token":"`+token+`","wrapped":"w","claim_secret":"`+testClaimSecret+`"}`)
	return code
}

func (r inviteRig) key(token, key string) int {
	r.t.Helper()
	code, _ := r.call("POST", "/api/pubkey", "", `{"token":"`+token+`","public_key":"`+key+`"}`)
	return code
}

// join is the whole of joining: a token, then a key.
func (r inviteRig) join(id string) string {
	r.t.Helper()
	tok := r.claim(id)
	if tok == "" {
		r.t.Fatalf("%s didn't let them in", id)
	}
	if code := r.key(tok, "key-"+id); code != 200 {
		r.t.Fatalf("registering the key from %s: %d", id, code)
	}
	return tok
}

func (r inviteRig) refused(id string) {
	r.t.Helper()
	if r.looksGood(id) {
		r.t.Errorf("%s still looks good", id)
	}
	if r.claim(id) != "" {
		r.t.Errorf("%s still lets someone in", id)
	}
}

// later moves everyone's join past joinTime.
func (r inviteRig) later() {
	r.srv.db.sql.Exec("UPDATE device_tokens SET created_at = created_at - 600")
}

func TestTheOtherLinksEndOnceSomeoneHasJoined(t *testing.T) {
	r := newInviteRig(t)
	finTok, fin, _ := joinedMember(t, r.srv, "Fin")
	jo := r.link("one", "", `,"grants_admin":true`)
	r.link("two", jo, "")
	if !r.looksGood("one") || !r.looksGood("two") {
		t.Fatal("an unused link doesn't look good")
	}
	tok := r.join("two")
	r.refused("one")
	if code := r.adopt("one", finTok); code != 403 || r.srv.db.userRole(fin) == "admin" {
		t.Errorf("a member could still use it: %d, now %s", code, r.srv.db.userRole(fin))
	}
	// Signing out everywhere doesn't bring it back.
	r.later()
	r.call("POST", "/api/device/signout", "", `{"token":"`+tok+`"}`)
	r.refused("one")
}

// Two links for the same person, opened at the same moment.
func TestTwoLinksOpenedTogether(t *testing.T) {
	r := newInviteRig(t)
	for n := range 20 {
		round := string(rune('a' + n))
		jo := r.link(round+"1", "", "")
		r.link(round+"2", jo, "")
		var toks [2]string
		var wg sync.WaitGroup
		start := make(chan struct{})
		for i, id := range []string{round + "1", round + "2"} {
			wg.Go(func() { <-start; toks[i] = r.claim(id) })
		}
		close(start)
		wg.Wait()
		if (toks[0] == "") == (toks[1] == "") {
			t.Fatalf("round %s: %v", round, toks)
		}
	}
}

// An existing member can use an admin invite on the account they have. Its
// other links don't then make somebody else an admin too.
func TestAnAdminInviteMakesOneAdmin(t *testing.T) {
	r := newInviteRig(t)
	benTok, ben, _ := joinedMember(t, r.srv, "Ben")
	finTok, fin, _ := joinedMember(t, r.srv, "Fin")
	jo := r.link("one", "", `,"grants_admin":true`)
	r.link("two", jo, `,"grants_admin":true`)
	if code := r.adopt("one", benTok); code != 200 || r.srv.db.userRole(ben) != "admin" {
		t.Fatalf("a member couldn't use it: %d", code)
	}
	r.adopt("two", finTok)
	if r.srv.db.userRole(fin) == "admin" {
		t.Error("the other link made a second member an admin")
	}
	r.join("two")
	if r.srv.db.userRole(jo) == "admin" {
		t.Error("the other link made a second person an admin")
	}
}

// The links into a DM. A member who uses one takes the invited person's place,
// which must never happen to someone who has come in.
func TestDMInvitesOtherLinks(t *testing.T) {
	for _, how := range []string{"joined", "adopted"} {
		t.Run(how, func(t *testing.T) {
			r := newInviteRig(t)
			anaTok, ana, _ := joinedMember(t, r.srv, "Ana")
			r.srv.db.setUserRole(ana, "admin") // so that Ana may invite
			benTok, _, _ := joinedMember(t, r.srv, "Ben")
			finTok, _, _ := joinedMember(t, r.srv, "Fin")
			dm, jo, err := r.srv.db.createUserInvite(ana, "one", "name", "boot", "self", testClaimHash, 0)
			if err != nil {
				t.Fatal(err)
			}
			if code, out := r.call("POST", "/api/invites", "", `{"token":"`+anaTok+`","id":"two","wrapped":"boot2","claim_hash":"`+testClaimHash+`","thread_id":"`+dm+`"}`); code != 200 {
				t.Fatalf("sending it again: %d %v", code, out)
			}
			if how == "joined" {
				r.join("two")
			} else if code := r.adopt("two", benTok); code != 200 {
				t.Fatalf("a member couldn't use it: %d", code)
			}
			r.refused("one")
			if code := r.adopt("one", finTok); code != 403 {
				t.Errorf("a member took their place: %d", code)
			}
			if how == "joined" && (!r.srv.db.userExists(jo) || !r.srv.db.threadMember(dm, jo)) {
				t.Error("the person who joined was removed")
			}
			var n int
			r.srv.db.sql.QueryRow("SELECT COUNT(*) FROM thread_members WHERE thread_id = ?", dm).Scan(&n)
			if n != 2 {
				t.Errorf("%d people in the DM", n)
			}
		})
	}
}

// Someone opened their link, but their browser never finished: the answer was
// lost, or the tab was closed. Their other link has to get them in.
func TestAJoinCutShort(t *testing.T) {
	for _, dm := range []bool{false, true} {
		r := newInviteRig(t)
		anaTok, ana, _ := joinedMember(t, r.srv, "Ana")
		r.srv.db.setUserRole(ana, "admin") // so that Ana may invite
		var jo string
		if dm {
			var thread string
			var err error
			if thread, jo, err = r.srv.db.createUserInvite(ana, "one", "name", "boot", "self", testClaimHash, 0); err != nil {
				t.Fatal(err)
			}
			defer func() {
				if w, ok, _ := r.srv.db.wrappedKeyFor(thread, jo); !ok || w != "w-two" {
					t.Error("they can't read the chat")
				}
			}()
			lost := r.claim("one")
			// The inviter can still send it again.
			if code, out := r.call("POST", "/api/invites", "", `{"token":"`+anaTok+`","id":"two","wrapped":"boot2","claim_hash":"`+testClaimHash+`","thread_id":"`+thread+`"}`); code != 200 {
				t.Fatalf("sending it again: %d %v", code, out)
			}
			r.finishWith(lost)
		} else {
			jo = r.link("one", "", `,"grants_admin":true`)
			r.link("two", jo, `,"grants_admin":true`)
			r.finishWith(r.claim("one"))
			if r.srv.db.userRole(jo) != "admin" {
				t.Error("they aren't an admin")
			}
		}
		if r.srv.db.userPublicKey(jo) != "key-two" {
			t.Error("their key isn't the one from the link that worked")
		}
	}
}

func (r inviteRig) finishWith(lost string) {
	r.t.Helper()
	r.refused("two") // the first browser may be about to finish
	r.later()
	r.join("two")
	if code := r.key(lost, "key-lost"); code != 403 {
		r.t.Errorf("the browser that never finished can still register: %d", code)
	}
}

// The browser did save its token, and only its key was held up. It registers
// the key when it's next opened, so the other link must leave it alone.
func TestAJoinThatIsStillGoing(t *testing.T) {
	r := newInviteRig(t)
	jo := r.link("one", "", "")
	r.link("two", jo, "")
	tok := r.claim("one")
	r.later()
	r.srv.db.tokenSeen(tok)
	r.refused("two")
	if code := r.key(tok, "key-one"); code != 200 {
		t.Errorf("registering late: %d", code)
	}
}

// Links that are meant to be used by someone who's already in.
func TestLinksForSomeoneWhoHasJoined(t *testing.T) {
	r := newInviteRig(t)
	tok, uid, _ := joinedMember(t, r.srv, "Ana")

	if code, out := r.call("POST", "/api/device-invites", "", `{"token":"`+tok+`","id":"laptop","wrapped":"their key","claim_hash":"`+testClaimHash+`"}`); code != 200 {
		t.Fatalf("%d %v", code, out)
	}
	if !r.looksGood("laptop") {
		t.Error("an add-a-device link doesn't look good")
	}
	if laptop := r.claim("laptop"); r.key(laptop, "pub-Ana") != 200 || !r.srv.tokenOK(tok) {
		t.Error("adding a device didn't work, or ended the first one")
	}

	// A bot's operator makes its invite again when it loses its session, and
	// its running copy carries on until then. So does the webhook service's.
	for name, more := range map[string]string{"bot": "", "hooks": `,"hooks_service":true`} {
		uid := r.link(name, "", `,"label":"Helper","agent":true`+more)
		first := r.join(name)
		r.link(name+"-again", uid, `,"agent":true`+more)
		if !r.looksGood(name + "-again") {
			t.Errorf("%s: its new invite doesn't look good", name)
		}
		if r.claim(name+"-again") == "" || !r.srv.tokenOK(first) {
			t.Errorf("%s: it couldn't connect again, or was cut off", name)
		}
	}

	// Removed, and invited back: a new place, with nothing held against it.
	if code, _ := r.call("POST", "/api/admin/users/"+uid+"/remove", "admintok", `{"member":true}`); code != 200 {
		t.Fatal(code)
	}
	r.link("back", "", "")
	back := r.claim("back")
	if code := r.key(back, "pub-Ana"); code != 200 {
		t.Errorf("invited back with the same key: %d", code)
	}
}

// person is what the admin's list says about someone.
func (r inviteRig) person(uid string) User {
	r.t.Helper()
	users, err := r.srv.db.listUsers()
	if err != nil {
		r.t.Fatal(err)
	}
	return findUser(r.t, users, uid)
}

func (r inviteRig) resend(id, uid string) int {
	r.t.Helper()
	code, _ := r.call("POST", "/api/admin/key-invites", "admintok", `{"id":"`+id+`","user_id":"`+uid+`","claim_hash":"`+testClaimHash+`"}`)
	return code
}

// Someone's only link was used up by a join that was cut short, so an admin
// sends them another.
func TestResendingToAJoinCutShort(t *testing.T) {
	r := newInviteRig(t)
	jo := r.link("one", "", "")
	lost := r.claim("one")
	if p := r.person(jo); !p.Joined || r.resend("soon", jo) != 409 {
		t.Error("they could still be joining")
	}
	r.later()
	if p := r.person(jo); p.Joined || p.JoinedAt != nil || p.PendingDM {
		t.Errorf("listed as %+v", p)
	}
	if code := r.resend("two", jo); code != 200 {
		t.Fatalf("resending: %d", code)
	}
	r.join("two")
	if r.srv.tokenOK(lost) || !r.person(jo).Joined {
		t.Error("they aren't in, or the browser that never finished still is")
	}

	// It can be cancelled too, and then nothing of it is left.
	kit := r.link("three", "", "")
	lost = r.claim("three")
	r.later()
	if code, _ := r.call("POST", "/api/admin/users/"+kit+"/remove", "admintok", `{"member":false}`); code != 200 || r.srv.tokenOK(lost) {
		t.Errorf("cancelling: %d, token still good: %v", code, r.srv.tokenOK(lost))
	}
}

// A join that did finish can't be opened again, however it's asked for.
func TestResendingNeverReopensAJoin(t *testing.T) {
	r := newInviteRig(t)
	ana := r.link("one", "", "")
	tok := r.join("one")
	r.later()
	if code := r.resend("two", ana); code != 409 {
		t.Errorf("resending to a member: %d", code)
	}
	r.call("POST", "/api/device/signout", "", `{"token":"`+tok+`"}`)
	if code := r.resend("two", ana); code != 409 {
		t.Errorf("resending to a member who has signed out: %d", code)
	}

	// The link was sent while the join looked cut short, and then it finished.
	jo := r.link("three", "", "")
	slow := r.claim("three")
	r.later()
	if code := r.resend("four", jo); code != 200 {
		t.Fatal(code)
	}
	if code := r.key(slow, "key-jo"); code != 200 {
		t.Fatalf("finishing late: %d", code)
	}
	r.refused("four")
	if code := r.resend("five", jo); code != 409 || !r.srv.tokenOK(slow) {
		t.Errorf("resending: %d", code)
	}

	// Their token is in a saved list, so it's a way in that they still have.
	pat := r.link("eight", "", "")
	r.claim("eight")
	r.later()
	r.srv.db.sql.Exec("UPDATE device_tokens SET saved = 1 WHERE user_id = ?", pat)
	if code := r.resend("nine", pat); code != 409 {
		t.Errorf("someone with a saved token: %d", code)
	}

	// No key and no connection, but there are messages: they're somebody.
	kit := r.link("six", "", "")
	r.claim("six")
	r.later()
	dm, _, _ := r.srv.db.createUserInvite(ana, "dm", "", "boot", "self", testClaimHash, 0)
	if _, err := r.srv.db.insertMessage(dm, "hello", kit); err != nil {
		t.Fatal(err)
	}
	if code := r.resend("seven", kit); code != 409 || !r.person(kit).Joined {
		t.Errorf("someone who has written: %d", code)
	}
	r.srv.db.sql.Exec("DELETE FROM device_tokens WHERE user_id = ?", kit)
	if code := r.resend("ten", kit); code != 409 || !r.person(kit).Joined {
		t.Errorf("someone who has written, with no token either: %d", code)
	}
	if code, _ := r.call("POST", "/api/admin/users/"+kit+"/remove", "admintok", `{"member":false}`); code != 409 {
		t.Errorf("cancelling them as an invite: %d", code)
	}
	var plan string
	r.srv.db.sql.QueryRow("EXPLAIN QUERY PLAN SELECT 1 FROM messages m WHERE m.author_hash = 'x'").Scan(new(int), new(int), new(int), &plan)
	if !strings.Contains(plan, "idx_messages_author") {
		t.Errorf("it reads every message to find out: %s", plan)
	}
}

// The admin's link would open a chat they have no key to. The member who
// invited them has the one that does, and sends it from the chat.
func TestADMInviteCutShort(t *testing.T) {
	r := newInviteRig(t)
	_, ana, _ := joinedMember(t, r.srv, "Ana")
	_, jo, err := r.srv.db.createUserInvite(ana, "one", "name", "boot", "self", testClaimHash, 0)
	if err != nil {
		t.Fatal(err)
	}
	lost := r.claim("one")
	r.later()
	if p := r.person(jo); p.Joined || !p.PendingDM {
		t.Errorf("listed as %+v", p)
	}
	// Removing the one who invited them takes the unused invite along.
	if err := r.srv.db.removeUser(ana); err != nil {
		t.Fatal(err)
	}
	if r.srv.db.userExists(jo) || r.srv.tokenOK(lost) {
		t.Error("something of it is left")
	}
}

// The People page says when an unused invite makes its person an admin.
func TestThePeoplePageKnowsWhoJoinsAsAnAdmin(t *testing.T) {
	r := newInviteRig(t)
	says := func(uid string) bool {
		t.Helper()
		users, err := r.srv.db.listUsers()
		if err != nil {
			t.Fatal(err)
		}
		return findUser(t, users, uid).JoinsAsAdmin
	}
	jo, kit := r.link("jo", "", `,"grants_admin":true`), r.link("kit", "", "")
	if !says(jo) || says(kit) {
		t.Errorf("jo %v, kit %v", says(jo), says(kit))
	}
	// Made again without saying so, it's still an admin's.
	r.link("jo2", jo, "")
	r.srv.db.sql.Exec("UPDATE key_invites SET expires_at = 1 WHERE id = 'jo'")
	if !says(jo) {
		t.Error("made again")
	}
	// A join that was cut short has used the link up, and left the role behind.
	r.claim("jo2")
	r.later()
	if !says(jo) {
		t.Error("cut short")
	}
	r.link("jo3", jo, "")
	r.join("jo3")
	if says(jo) || r.srv.db.userRole(jo) != "admin" {
		t.Errorf("joined: %v, %s", says(jo), r.srv.db.userRole(jo))
	}
}
