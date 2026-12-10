package messenger

import (
	"strings"
	"testing"
	"time"
)

// keyGrantingBot seeds a vetted bot that has a device and holds the space key:
// what lets an "anyone with the link" link work with no admin online.
func keyGrantingBot(t *testing.T, srv *Server) string {
	t.Helper()
	_, uid, _ := joinedMember(t, srv, "Eleven")
	for _, q := range []string{
		"UPDATE users SET is_agent = 1 WHERE id = ?",
		"INSERT OR REPLACE INTO bot_configs(user_id, available_to_members, updated_at) VALUES(?, 1, 0)",
		"INSERT OR REPLACE INTO instance_keys(user_id, wrapped) VALUES(?, 'wrapped-for-bot')",
	} {
		if _, err := srv.db.sql.Exec(q, uid); err != nil {
			t.Fatal(err)
		}
	}
	return uid
}

func TestJoinLinkAutoNeedsBot(t *testing.T) {
	ts, srv := newTestServer(t)
	tokAdm, _, link := newJoinLink(t, ts.URL, srv, `{"label":"newsletter"}`)
	if code, out := modAdminPost(t, ts.URL+"/api/admin/join-links/"+link, tokAdm, `{"approval":"auto"}`); code != 409 {
		t.Fatalf("switching to auto with no bot: want 409, got %d %v", code, out)
	}
	_, list := modAdminGet(t, ts.URL+"/api/admin/join-links", tokAdm)
	if list["auto_blocked"] != "no_bot" {
		t.Fatalf("auto_blocked: %v", list["auto_blocked"])
	}
	keyGrantingBot(t, srv)
	if code, out := modAdminPost(t, ts.URL+"/api/admin/join-links/"+link, tokAdm, `{"approval":"auto"}`); code != 200 {
		t.Fatalf("switch to auto: %d %v", code, out)
	}
	assertAudit(t, srv, "joinlink.approval.auto")
	if code, _ := modAdminPost(t, ts.URL+"/api/admin/join-links/"+link, tokAdm, `{"approval":"sometimes"}`); code != 400 {
		t.Fatalf("bad approval: want 400, got %d", code)
	}
	// Back to manual is always allowed.
	if code, _ := modAdminPost(t, ts.URL+"/api/admin/join-links/"+link, tokAdm, `{"approval":"manual"}`); code != 200 {
		t.Fatalf("switch back to manual: %d", code)
	}
}

// An auto link lets the knock straight in: the pending token is a working
// device token at once, the admins' queue stays empty, and the arrival shows
// up in the Admin app's recent joins.
func TestJoinLinkAutoApproves(t *testing.T) {
	ts, srv := newTestServer(t)
	keyGrantingBot(t, srv)
	tokAdm, uidAdm, link := newJoinLink(t, ts.URL, srv, `{"label":"Newsletter","approval":"auto"}`)

	_, look := getJSON(t, ts.URL+"/api/join-link/"+link)
	if look["approval"] != "auto" || look["seats_full"] != false {
		t.Fatalf("lookup: %v", look)
	}
	code, out := knock(t, ts.URL+"/api/join-link/"+link+"/knock", "203.0.113.9", knockBody("pub-sam", uidAdm))
	if code != 200 || out["status"] != "approved" || out["user_id"] == "" {
		t.Fatalf("knock: %d %v", code, out)
	}
	uid := out["user_id"].(string)
	_, st := getJSON(t, ts.URL+"/api/join-request?token="+out["token"].(string))
	if st["status"] != "approved" || st["user_id"] != uid {
		t.Fatalf("status: %v", st)
	}
	if got := srv.db.userPublicKey(uid); got != "pub-sam" {
		t.Fatalf("public key registered: %q", got)
	}
	var by, invitedBy, via string
	srv.db.sql.QueryRow("SELECT decided_by FROM join_requests WHERE user_id = ?", uid).Scan(&by)
	srv.db.sql.QueryRow("SELECT invited_by, joined_via FROM users WHERE id = ?", uid).Scan(&invitedBy, &via)
	if by != "auto" || invitedBy != "" || via != link {
		t.Fatalf("decided_by %q invited_by %q joined_via %q", by, invitedBy, via)
	}
	assertAudit(t, srv, "join.auto")
	if n := srv.db.pendingJoinRequests(""); n != 0 {
		t.Fatalf("queue should be empty, %d pending", n)
	}
	_, list := modAdminGet(t, ts.URL+"/api/admin/join-links", tokAdm)
	recent, _ := list["recent"].([]any)
	if len(recent) != 1 || recent[0].(map[string]any)["user_id"] != uid || recent[0].(map[string]any)["instant"] != true ||
		recent[0].(map[string]any)["link_label"] != "Newsletter" {
		t.Fatalf("recent: %v", list["recent"])
	}
	counts, err := srv.db.linkJoinsSince(time.Now().Add(-time.Minute).Unix(), true)
	if err != nil || len(counts) != 1 || counts[0].Label != "Newsletter" || counts[0].N != 1 {
		t.Fatalf("instant joins: %v %v", counts, err)
	}
}

// On a per-seat plan an auto link stops at the paid head count: the knock
// waits in the queue, and the join page is told why.
func TestJoinLinkAutoStopsAtPaidSeats(t *testing.T) {
	ts, srv := newTestServer(t)
	keyGrantingBot(t, srv)
	tokAdm, uidAdm, link := newJoinLink(t, ts.URL, srv, `{"label":"Poster","approval":"auto"}`)
	srv.paidSeats = srv.db.peopleCount() // every paid seat taken (the bot doesn't count)

	_, look := getJSON(t, ts.URL+"/api/join-link/"+link)
	if look["approval"] != "manual" || look["seats_full"] != true {
		t.Fatalf("lookup with full seats: %v", look)
	}
	code, out := knock(t, ts.URL+"/api/join-link/"+link+"/knock", "203.0.113.10", knockBody("pub-kim", uidAdm))
	if code != 200 || out["status"] != "pending" {
		t.Fatalf("knock: %d %v", code, out)
	}
	if n := srv.db.pendingJoinRequests(link); n != 1 {
		t.Fatalf("want the knock queued, %d pending", n)
	}
	_, list := modAdminGet(t, ts.URL+"/api/admin/join-links", tokAdm)
	seats, _ := list["seats"].(map[string]any)
	if seats["paid"] != seats["used"] {
		t.Fatalf("seats: %v", list["seats"])
	}
	// A seat frees up (or the plan grows): the next knock walks in.
	srv.paidSeats++
	code, out = knock(t, ts.URL+"/api/join-link/"+link+"/knock", "203.0.113.11", knockBody("pub-lee", uidAdm))
	if code != 200 || out["status"] != "approved" {
		t.Fatalf("knock with a free seat: %d %v", code, out)
	}
}

// An auto link in a space whose bot has gone falls back to the queue rather
// than letting someone in who'd never get the key.
func TestJoinLinkAutoFallsBackWithoutBot(t *testing.T) {
	ts, srv := newTestServer(t)
	bot := keyGrantingBot(t, srv)
	_, uidAdm, link := newJoinLink(t, ts.URL, srv, `{"label":"Bio","approval":"auto"}`)
	srv.db.sql.Exec("DELETE FROM instance_keys WHERE user_id = ?", bot)
	code, out := knock(t, ts.URL+"/api/join-link/"+link+"/knock", "203.0.113.12", knockBody("pub-ana", uidAdm))
	if code != 200 || out["status"] != "pending" {
		t.Fatalf("knock: %d %v", code, out)
	}
}

func TestJoinedNoticeText(t *testing.T) {
	_, body := joinedNoticeText("Riverside", []linkCount{{"Newsletter", 1}})
	if !strings.HasPrefix(body, "Someone new joined from the Newsletter link.") {
		t.Fatalf("one: %q", body)
	}
	_, body = joinedNoticeText("Riverside", []linkCount{{"Newsletter", 1204}})
	if !strings.HasPrefix(body, "1,204 people joined from the Newsletter link.") {
		t.Fatalf("many, one link: %q", body)
	}
	_, body = joinedNoticeText("Riverside", []linkCount{{"Newsletter", 2}, {"Poster", 1}})
	if !strings.HasPrefix(body, "3 people joined from your join links.") {
		t.Fatalf("many links: %q", body)
	}
}
