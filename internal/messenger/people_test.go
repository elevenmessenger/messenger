package messenger

import (
	"strings"
	"testing"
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
	// Exactly what the old console sends: no body.
	if code, _ := modAdminPost(t, url+"/api/admin/users/"+uid+"/remove", admin, ""); code != 409 {
		t.Fatalf("cancelling a member's \"invite\": %d, want 409", code)
	}
	if !srv.db.userExists(uid) || groupBlobs(t, srv, gid) != "from-member" {
		t.Fatalf("the member or their message is gone: %q", groupBlobs(t, srv, gid))
	}
	// The app's own Remove still works, and still says so in the log.
	if code, _ := modAdminPost(t, url+"/api/admin/users/"+uid+"/remove", admin, `{"member":true}`); code != 200 {
		t.Fatalf("removing a member: %d", code)
	}
	if srv.db.userExists(uid) {
		t.Fatal("the member is still here")
	}
	if log, _ := srv.db.listAudit(0, 10); len(log) != 1 || log[0].SubjectID != uid {
		t.Fatalf("audit: %v, want the one removal", log)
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
	if err := db.deleteDeviceToken(tok); err != nil {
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
