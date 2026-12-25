package messenger

import (
	"net/http"
	"strconv"
	"strings"
	"testing"
	"time"
)

// 🤖 A member who signed out everywhere has no device tokens, which is also
// what an invite nobody used looks like. These pin that nothing treats the one
// as the other: cancelling that "invite" used to delete the member and every
// message they had written.

var mintBody = `{"id":"again","claim_hash":"` + testClaimHash + `","user_id":"`

// signedOutMember is an admin, plus a member who wrote in a shared group and
// then signed out of their only device.
func signedOutMember(t *testing.T) (url, admin, uid, gid string, srv *Server) {
	t.Helper()
	ts, srv := newTestServer(t)
	admin, uidAdm, _ := joinedMember(t, srv, "Root")
	if err := srv.db.setUserRole(uidAdm, "admin"); err != nil {
		t.Fatal(err)
	}
	tok, uid, _ := joinedMember(t, srv, "Member")
	gid, err := srv.db.createThread("group", "", []ThreadMemberKey{{UserID: uidAdm, Wrapped: "w"}, {UserID: uid, Wrapped: "w"}})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := srv.db.insertMessage(gid, "from-member", uid); err != nil {
		t.Fatal(err)
	}
	if code, _ := modPost(t, ts.URL+"/api/device/signout", `{"token":"`+tok+`"}`); code != 200 {
		t.Fatalf("signout: %d", code)
	}
	return ts.URL, admin, uid, gid, srv
}

// removeAs is POST …/remove with exactly these headers: the server reads the
// ones a caller leaves out.
func removeAs(t *testing.T, url, uid, bearer, body string, h http.Header) int {
	t.Helper()
	req, err := http.NewRequest("POST", url+"/api/admin/users/"+uid+"/remove", strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	for k, v := range h {
		req.Header[k] = v
	}
	req.Header.Set("Authorization", "Bearer "+bearer)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	return resp.StatusCode
}

func groupBlobs(t *testing.T, srv *Server, gid string) string {
	t.Helper()
	rows, err := srv.db.messagesAfter(gid, 0, 100)
	if err != nil {
		t.Fatal(err)
	}
	var out []string
	for _, m := range rows {
		out = append(out, m.Blob)
	}
	return strings.Join(out, ",")
}

func TestCancelInviteNeverDeletesAMember(t *testing.T) {
	url, admin, uid, gid, srv := signedOutMember(t)
	// An older console says nothing about who it means. It signs in with the
	// admin token, or with whatever token was put in its link.
	browser := http.Header{"Origin": {url}}
	for name, c := range map[string]struct {
		bearer, body string
		h            http.Header
	}{
		"older console":                       {"admintok", "", browser},
		"admin token, no browser":             {"admintok", "", nil},
		"older console with a device token":   {admin, "", browser},
		"older console, page's Origin hidden": {admin, "", http.Header{"Origin": {"null"}}},
		"console":                             {admin, `{"member":false}`, nil},
	} {
		if code := removeAs(t, url, uid, c.bearer, c.body, c.h); code != 409 {
			t.Errorf("%s: %d, want 409", name, code)
		}
	}
	if !srv.db.userExists(uid) || groupBlobs(t, srv, gid) != "from-member" {
		t.Fatalf("the member or their message is gone: %q", groupBlobs(t, srv, gid))
	}
}

// Removing a member on purpose keeps working, for the apps people already have
// too: they can't be made to update.
func TestAppsStillRemoveMembers(t *testing.T) {
	for name, c := range map[string]struct {
		body string
		h    http.Header
	}{
		// LChatAPI.adminRemoveUser up to 0.9.18: no body, no Content-Type.
		"released iPhone and Mac apps": {"", nil},
		// shell.js removeFromSpace before this change, in a tab left open.
		"web app already open": {"", http.Header{"Origin": {"null"}, "Content-Type": {"application/json"}}},
		"apps from now on":     {`{"member":true}`, http.Header{"Content-Type": {"application/json"}}},
	} {
		t.Run(name, func(t *testing.T) {
			url, admin, uid, _, srv := signedOutMember(t)
			if _, err := srv.db.createDeviceToken(uid, ""); err != nil { // signed in, as most are
				t.Fatal(err)
			}
			if code := removeAs(t, url, uid, admin, c.body, c.h); code != 200 {
				t.Fatalf("%d, want 200", code)
			}
			if srv.db.userExists(uid) {
				t.Fatal("the member is still here")
			}
			if log, _ := srv.db.listAudit(0, 10); len(log) != 1 || log[0].SubjectID != uid {
				t.Fatalf("audit: %v, want the one removal", log)
			}
		})
	}
}

func TestResendRefusedForAMember(t *testing.T) {
	url, admin, uid, _, srv := signedOutMember(t)
	if code, _ := modAdminPost(t, url+"/api/admin/key-invites", admin, mintBody+uid+`"}`); code != 409 {
		t.Fatalf("resending a member's invite: %d, want 409", code)
	}
	if _, found, _ := srv.db.getKeyInvite("again"); found {
		t.Fatal("a refused resend left a usable invite behind")
	}
	// With their own key locked inside it's an add-device link, as before.
	if code, _ := modAdminPost(t, url+"/api/admin/key-invites", admin, mintBody+uid+`","wrapped":"key"}`); code != 200 {
		t.Fatalf("an add-device link: %d", code)
	}
}

// What the buttons are really for keeps working, for people and for bots.
func TestPendingInvitesAndBotsStillManaged(t *testing.T) {
	url, admin, _, _, srv := signedOutMember(t)
	invited, _ := srv.db.createUser("")
	_, bot, _ := joinedMember(t, srv, "Helper")
	if err := srv.db.setUserAgent(bot); err != nil {
		t.Fatal(err)
	}
	for name, id := range map[string]string{"an unused invite": invited, "a bot": bot} {
		mint := strings.Replace(mintBody, "again", "again-"+id, 1)
		if code, _ := modAdminPost(t, url+"/api/admin/key-invites", admin, mint+id+`"}`); code != 200 {
			t.Fatalf("resending to %s: %d", name, code)
		}
		if code, _ := modAdminPost(t, url+"/api/admin/users/"+id+"/remove", admin, ""); code != 200 {
			t.Fatalf("removing %s: %d", name, code)
		}
	}
}

func TestListUsersKnowsWhoJoined(t *testing.T) {
	_, _, uid, _, srv := signedOutMember(t)
	invited, _ := srv.db.createUser("")
	users, err := srv.db.listUsers()
	if err != nil {
		t.Fatal(err)
	}
	for _, u := range users {
		if want := u.ID != invited; u.Joined != want {
			t.Errorf("%s joined = %v, want %v", u.ID, u.Joined, want)
		}
		if u.ID == uid && u.Devices != 0 {
			t.Errorf("devices = %d, want 0", u.Devices)
		}
	}
}

// Someone invited into a DM, who joined it and later signed out.
func signedOutInvitee(t *testing.T) (db *DB, inviter, invitee, dm string) {
	t.Helper()
	db = newTestDB(t)
	inviter, _ = db.createUser("Paul")
	db.setUserPublicKey(inviter, "pub-paul", "")
	dm, invitee, err := db.createUserInvite(inviter, "inv1", "Bea", "boot", "self", testClaimHash, 0)
	if err != nil {
		t.Fatal(err)
	}
	tok, ok, err := db.claimKeyInvite("inv1", "Bea", "bea-key", testClaimSecret)
	if err != nil || !ok {
		t.Fatalf("claim: %v %v", ok, err)
	}
	db.setUserPublicKey(invitee, "pub-bea", "")
	if _, err := db.insertMessage(dm, "from-bea", invitee); err != nil {
		t.Fatal(err)
	}
	if _, err := db.endDeviceToken(tok, false); err != nil {
		t.Fatal(err)
	}
	return db, inviter, invitee, dm
}

// Removing the inviter tears down DMs nobody joined, and only those.
func TestRemovingInviterKeepsASignedOutInviteesChat(t *testing.T) {
	db, inviter, invitee, dm := signedOutInvitee(t)
	if err := db.removeUser(inviter); err != nil {
		t.Fatal(err)
	}
	rows, _ := db.messagesAfter(dm, 0, 100)
	if db.threadKind(dm) != "dm" || !db.userExists(invitee) || len(rows) != 1 {
		t.Fatalf("kind %q, invitee kept %v, messages %d", db.threadKind(dm), db.userExists(invitee), len(rows))
	}
}

// A leftover second link must not sign anyone in as them, signed out or not.
func TestLeftoverInviteDeadAfterSignOut(t *testing.T) {
	db, _, invitee, dm := signedOutInvitee(t)
	if err := db.createKeyInvite("inv2", invitee, "", testClaimHash, 0); err != nil {
		t.Fatal(err)
	}
	if _, err := db.sql.Exec("UPDATE key_invites SET thread_id = ? WHERE id = 'inv2'", dm); err != nil {
		t.Fatal(err)
	}
	if _, ok, _ := db.claimKeyInvite("inv2", "Someone", "other-key", testClaimSecret); ok {
		t.Fatal("a leftover link signed someone in as a member who had signed out")
	}
}

// After someone signs out everywhere, the token in their saved list is still
// good (owntoken.go). It makes them joined, not signed in, and the console must
// neither delete them nor cancel it.
func TestOnlyTheSavedListsTokenLeft(t *testing.T) {
	r := newOwnRig(t) // no key yet, so the token is the only sign they joined
	browser := r.own(r.list, true)
	r.signOut(browser, false)

	look := func() User {
		t.Helper()
		users, err := r.s.db.listUsers()
		if err != nil {
			t.Fatal(err)
		}
		return findUser(t, users, r.uid)
	}
	if u := look(); !u.Joined || u.Devices != 0 {
		t.Errorf("joined = %v with %d devices, want a member with none", u.Joined, u.Devices)
	}
	if code := removeAs(t, r.url, r.uid, "admintok", `{"member":false}`, nil); code != 409 {
		t.Errorf("console cancel: %d, want 409", code)
	}
	r.wantValid("the list's token", r.list, true)

	r.s.db.tokenSeen(r.list) // an app restored from the list connects with it
	if u := look(); u.Devices != 1 {
		t.Errorf("devices = %d with an app on the list's token, want 1", u.Devices)
	}

	// One that has gone quiet, a bot's say, still joined when it did.
	if _, err := r.s.db.sql.Exec("UPDATE device_tokens SET saved = 0, last_seen = 1"); err != nil {
		t.Fatal(err)
	}
	if u := look(); !u.Joined || u.JoinedAt == nil || u.Devices != 0 {
		t.Errorf("idle: joined = %v, at %v, with %d devices", u.Joined, u.JoinedAt, u.Devices)
	}
}

// 🤖 Admin's People page lists everyone, including members the admin shares no
// chat with, whose names are still sealed when they leave the server.
func TestListUsersForThePeoplePage(t *testing.T) {
	ts, srv := newTestServer(t)
	admin, uidAdm, _ := joinedMember(t, srv, "Root")
	if err := srv.db.setUserRole(uidAdm, "admin"); err != nil {
		t.Fatal(err)
	}
	_, uid, _ := joinedMember(t, srv, "Finn")
	waiting, err := srv.db.createUser("")
	if err != nil {
		t.Fatal(err)
	}
	const day = 86400
	now := time.Now().Unix()
	for _, q := range []string{
		"UPDATE users SET label = '', label_blob = 'sealed-name', avatar_blob = 'photo', invited_by = '" + uidAdm + "', joined_via = 'l1' WHERE id = '" + uid + "'",
		"INSERT INTO join_links(id, label, created_by, created_at) VALUES('l1', 'Newsletter', '', 1)",
		// They joined a month ago, and signed in on a new device today.
		"UPDATE event_journal SET ts = " + strconv.FormatInt(now-30*day, 10) + " WHERE kind = 'join' AND thread_id = '" + uid + "'",
	} {
		if _, err := srv.db.sql.Exec(q); err != nil {
			t.Fatal(err)
		}
	}
	for range 2 {
		if _, err := srv.db.createReport(uidAdm, uid, "", nil); err != nil {
			t.Fatal(err)
		}
	}

	code, out := modAdminGet(t, ts.URL+"/api/admin/users", admin)
	if code != 200 {
		t.Fatalf("list: %d", code)
	}
	row := func(id string) map[string]any {
		for _, u := range out["users"].([]any) {
			if u := u.(map[string]any); u["id"] == id {
				return u
			}
		}
		t.Fatalf("%s isn't listed", id)
		return nil
	}
	finn := row(uid)
	for k, want := range map[string]any{
		"label": "", "label_blob": "sealed-name", "avatar": "photo", "public_key": "pub-Finn",
		"invited_by": uidAdm, "joined_via": "Newsletter", "named_in": 2.0, "joined": true, "joined_at": float64(now - 30*day),
	} {
		if finn[k] != want {
			t.Errorf("%s = %v, want %v", k, finn[k], want)
		}
	}
	w := row(waiting)
	if w["joined"] != false || w["joined_at"] != nil || w["named_in"] != nil {
		t.Errorf("waiting: %v", w)
	}

	// From before joins were journalled: the day they were added, not today.
	if _, err := srv.db.sql.Exec("DELETE FROM event_journal WHERE kind = 'join'"); err != nil {
		t.Fatal(err)
	}
	if _, err := srv.db.sql.Exec("UPDATE users SET created_at = 1000 WHERE id = ?", uid); err != nil {
		t.Fatal(err)
	}
	users, err := srv.db.listUsers()
	if err != nil {
		t.Fatal(err)
	}
	if at := findUser(t, users, uid).JoinedAt; at == nil || *at != 1000 {
		t.Errorf("older member joined at %v, want 1000", at)
	}
	var plan string
	if err := srv.db.sql.QueryRow("EXPLAIN QUERY PLAN SELECT MIN(j.ts) FROM event_journal j WHERE j.kind = 'join' AND j.thread_id = 'x'").Scan(new(int), new(int), new(int), &plan); err != nil || !strings.Contains(plan, "idx_journal_joins") {
		t.Errorf("reads the whole journal: %q %v", plan, err)
	}
}
