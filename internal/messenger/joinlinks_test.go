package messenger

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"
)

// knock posts a knock from a given client IP (the router's X-Forwarded-For).
func knock(t *testing.T, url, ip, body string) (int, map[string]any) {
	t.Helper()
	req, _ := http.NewRequest("POST", url, strings.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Forwarded-For", ip)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("knock: %v", err)
	}
	defer resp.Body.Close()
	out := map[string]any{}
	_ = json.NewDecoder(resp.Body).Decode(&out)
	return resp.StatusCode, out
}

func getJSON(t *testing.T, url string) (int, map[string]any) {
	t.Helper()
	resp, err := http.Get(url)
	if err != nil {
		t.Fatalf("get %s: %v", url, err)
	}
	defer resp.Body.Close()
	out := map[string]any{}
	_ = json.NewDecoder(resp.Body).Decode(&out)
	return resp.StatusCode, out
}

// newJoinLink makes an admin member and a link; returns the admin's device
// token, their uid, and the link id.
func newJoinLink(t *testing.T, ts string, srv *Server, policy string) (string, string, string) {
	t.Helper()
	tokAdm, uidAdm, _ := joinedMember(t, srv, "Root")
	if err := srv.db.setUserRole(uidAdm, "admin"); err != nil {
		t.Fatal(err)
	}
	code, out := modAdminPost(t, ts+"/api/admin/join-links", tokAdm, policy)
	if code != 200 {
		t.Fatalf("create link: %d %v", code, out)
	}
	return tokAdm, uidAdm, out["id"].(string)
}

func knockBody(pub, adminID string) string {
	return `{"public_key":"` + pub + `","blobs":[{"admin_id":"` + adminID + `","blob":"sealed-intro"}]}`
}

// The whole manual path: mint, look up, knock, queue, approve — and the
// pending token becomes the member's device token without ever being able to
// read anything while it waited.
func TestJoinLinkKnockAndApprove(t *testing.T) {
	ts, srv := newTestServer(t)
	tokAdm, uidAdm, link := newJoinLink(t, ts.URL, srv, `{"label":"newsletter","max_joins":1}`)

	// A default open group the joiner should land in.
	_, _, tid := joinedMember(t, srv, "Host")
	if _, err := srv.db.sql.Exec("UPDATE threads SET visibility = 'open', default_join = 1 WHERE id = ?", tid); err != nil {
		t.Fatal(err)
	}

	// The lookup hands out the admins to seal to, never anything keyed.
	code, look := getJSON(t, ts.URL+"/api/join-link/"+link)
	if code != 200 || look["ok"] != true {
		t.Fatalf("lookup: %d %v", code, look)
	}
	admins := look["admins"].([]any)
	if len(admins) != 1 || admins[0].(map[string]any)["user_id"] != uidAdm || admins[0].(map[string]any)["public_key"] != "pub-Root" {
		t.Fatalf("admins: %v", admins)
	}

	// Intros must be addressed to admins.
	if code, _ := knock(t, ts.URL+"/api/join-link/"+link+"/knock", "203.0.113.1", knockBody("pub-sam", tid)); code != 400 {
		t.Fatalf("blob to a non-admin should be 400, got %d", code)
	}
	if code, _ := knock(t, ts.URL+"/api/join-link/"+link+"/knock", "203.0.113.1", `{"public_key":"pub-sam","blobs":[]}`); code != 400 {
		t.Fatalf("no blobs should be 400, got %d", code)
	}
	code, k := knock(t, ts.URL+"/api/join-link/"+link+"/knock", "203.0.113.1", knockBody("pub-sam", uidAdm))
	if code != 200 {
		t.Fatalf("knock: %d %v", code, k)
	}
	reqID, tok := k["id"].(string), k["token"].(string)

	// The same key can't knock twice.
	if code, _ := knock(t, ts.URL+"/api/join-link/"+link+"/knock", "203.0.113.2", knockBody("pub-sam", uidAdm)); code != 409 {
		t.Fatalf("duplicate key should be 409, got %d", code)
	}

	// Pending: the token polls its status and nothing else.
	if code, st := getJSON(t, ts.URL+"/api/join-request?token="+tok); code != 200 || st["status"] != "pending" {
		t.Fatalf("status: %d %v", code, st)
	}
	if srv.tokenOK(tok) {
		t.Fatal("a pending token must not be a device token")
	}
	if code, _ := getJSON(t, ts.URL+"/api/threads?token="+tok); code != 403 {
		t.Fatalf("pending token read threads: %d", code)
	}

	// The admin member sees their own sealed copy; the console sees metadata.
	code, q := modAdminGet(t, ts.URL+"/api/admin/join-requests", tokAdm)
	if code != 200 {
		t.Fatalf("queue: %d", code)
	}
	rows := q["requests"].([]any)
	if len(rows) != 1 {
		t.Fatalf("want 1 request, got %v", rows)
	}
	row := rows[0].(map[string]any)
	if row["id"] != reqID || row["blob"] != "sealed-intro" || row["link_label"] != "newsletter" || row["public_key"] != "pub-sam" {
		t.Fatalf("row: %v", row)
	}
	_, q = modAdminGet(t, ts.URL+"/api/admin/join-requests", "admintok")
	if b, has := q["requests"].([]any)[0].(map[string]any)["blob"]; has {
		t.Fatalf("console must not get a sealed intro, got %v", b)
	}

	code, ap := modAdminPost(t, ts.URL+"/api/admin/join-requests/"+reqID+"/approve", tokAdm, `{}`)
	if code != 200 {
		t.Fatalf("approve: %d %v", code, ap)
	}
	uid := ap["user_id"].(string)
	if ap["public_key"] != "pub-sam" {
		t.Fatalf("approve should hand back the key to wrap to: %v", ap)
	}

	// The token the joiner already holds now works.
	if !srv.tokenOK(tok) {
		t.Fatal("approved token should be a device token")
	}
	if code, st := getJSON(t, ts.URL+"/api/join-request?token="+tok); code != 200 || st["status"] != "approved" || st["user_id"] != uid {
		t.Fatalf("status after approve: %d %v", code, st)
	}
	if got := srv.db.userPublicKey(uid); got != "pub-sam" {
		t.Fatalf("public key = %q", got)
	}
	if !srv.db.threadMember(tid, uid) {
		t.Fatal("joiner should be in the default group")
	}
	var invitedBy, via, label string
	srv.db.sql.QueryRow("SELECT invited_by, joined_via, label FROM users WHERE id = ?", uid).Scan(&invitedBy, &via, &label)
	if invitedBy != uidAdm || via != link || label != "" {
		t.Fatalf("lineage: invited_by=%q joined_via=%q label=%q", invitedBy, via, label)
	}
	var blobs int
	srv.db.sql.QueryRow("SELECT COUNT(*) FROM join_request_blobs").Scan(&blobs)
	if blobs != 0 {
		t.Fatalf("sealed intros should be deleted on approval, %d left", blobs)
	}

	// Decided once.
	if code, _ := modAdminPost(t, ts.URL+"/api/admin/join-requests/"+reqID+"/approve", tokAdm, `{}`); code != 409 {
		t.Fatalf("second approve should be 409, got %d", code)
	}
	// max_joins = 1 is now used up.
	if _, look := getJSON(t, ts.URL+"/api/join-link/"+link); look["ok"] != false || look["reason"] != "full" {
		t.Fatalf("full link lookup: %v", look)
	}
	if code, _ := knock(t, ts.URL+"/api/join-link/"+link+"/knock", "203.0.113.3", knockBody("pub-kim", uidAdm)); code != 410 {
		t.Fatalf("knock on a full link should be 410, got %d", code)
	}
	assertAudit(t, srv, "join.approved")
}

func TestJoinLinkDecline(t *testing.T) {
	ts, srv := newTestServer(t)
	tokAdm, uidAdm, link := newJoinLink(t, ts.URL, srv, `{"label":"conference"}`)
	_, k := knock(t, ts.URL+"/api/join-link/"+link+"/knock", "203.0.113.1", knockBody("pub-sam", uidAdm))
	reqID, tok := k["id"].(string), k["token"].(string)

	if code, _ := modAdminPost(t, ts.URL+"/api/admin/join-requests/"+reqID+"/decline", tokAdm, `{}`); code != 200 {
		t.Fatalf("decline: %d", code)
	}
	if _, st := getJSON(t, ts.URL+"/api/join-request?token="+tok); st["status"] != "declined" || st["user_id"] != nil {
		t.Fatalf("status after decline: %v", st)
	}
	if srv.tokenOK(tok) {
		t.Fatal("a declined token must not work")
	}
	var blobs int
	srv.db.sql.QueryRow("SELECT COUNT(*) FROM join_request_blobs").Scan(&blobs)
	if blobs != 0 {
		t.Fatalf("sealed intros should be deleted on decline, %d left", blobs)
	}
	if code, _ := modAdminPost(t, ts.URL+"/api/admin/join-requests/"+reqID+"/approve", tokAdm, `{}`); code != 409 {
		t.Fatalf("approve after decline should be 409, got %d", code)
	}
	if code, _ := modAdminPost(t, ts.URL+"/api/admin/join-requests/nope/decline", tokAdm, `{}`); code != 404 {
		t.Fatalf("unknown request should be 404, got %d", code)
	}

	// The status row outlives the decision only for the read-back window.
	srv.db.sql.Exec("UPDATE join_requests SET decided_at = ?", time.Now().Add(-joinDecidedKeep-time.Hour).Unix())
	srv.db.purgeJoinRequests()
	if code, _ := getJSON(t, ts.URL+"/api/join-request?token="+tok); code != 404 {
		t.Fatalf("purged request should be 404, got %d", code)
	}
}

// Admin-side policy: labels are required, auto-approve isn't offered yet,
// pausing is audited, revoke and rotate close the old link.
func TestJoinLinkPolicy(t *testing.T) {
	ts, srv := newTestServer(t)
	tokAdm, uidAdm, link := newJoinLink(t, ts.URL, srv, `{"label":"newsletter"}`)

	if code, _ := modAdminPost(t, ts.URL+"/api/admin/join-links", tokAdm, `{}`); code != 400 {
		t.Fatalf("missing label should be 400, got %d", code)
	}
	if code, _ := modAdminPost(t, ts.URL+"/api/admin/join-links", tokAdm, `{"label":"x","approval":"auto"}`); code != 409 {
		t.Fatalf("auto approval with no bot to hand over the key should be 409, got %d", code)
	}
	if code, _ := modAdminPost(t, ts.URL+"/api/admin/join-links", tokAdm, `{"label":"`+strings.Repeat("a", 81)+`"}`); code != 400 {
		t.Fatalf("long label should be 400, got %d", code)
	}
	// Members can't mint links.
	tokMem, _, _ := joinedMember(t, srv, "Member")
	if code, _ := modAdminPost(t, ts.URL+"/api/admin/join-links", tokMem, `{"label":"x"}`); code != 401 {
		t.Fatalf("member mint should be 401, got %d", code)
	}

	// Pause closes the link and leaves a paper trail; resume reopens it.
	if code, _ := modAdminPost(t, ts.URL+"/api/admin/join-links/"+link, tokAdm, `{"paused":true}`); code != 200 {
		t.Fatalf("pause: %d", code)
	}
	if _, look := getJSON(t, ts.URL+"/api/join-link/"+link); look["ok"] != false || look["reason"] != "closed" {
		t.Fatalf("paused lookup: %v", look)
	}
	assertAudit(t, srv, "joinlink.paused")
	modAdminPost(t, ts.URL+"/api/admin/join-links/"+link, tokAdm, `{"paused":false}`)
	if _, look := getJSON(t, ts.URL+"/api/join-link/"+link); look["ok"] != true {
		t.Fatalf("resumed lookup: %v", look)
	}

	// Expiry.
	past := time.Now().Add(-time.Minute).Unix()
	modAdminPost(t, ts.URL+"/api/admin/join-links/"+link, tokAdm, fmt.Sprintf(`{"expires_at":%d}`, past))
	if _, look := getJSON(t, ts.URL+"/api/join-link/"+link); look["reason"] != "expired" {
		t.Fatalf("expired lookup: %v", look)
	}
	modAdminPost(t, ts.URL+"/api/admin/join-links/"+link, tokAdm, `{"expires_at":0}`)

	// A pending knock survives its link's rotation and stays decidable.
	_, k := knock(t, ts.URL+"/api/join-link/"+link+"/knock", "203.0.113.1", knockBody("pub-sam", uidAdm))
	code, rot := modAdminPost(t, ts.URL+"/api/admin/join-links/"+link+"/rotate", tokAdm, `{}`)
	if code != 200 || rot["id"] == link {
		t.Fatalf("rotate: %d %v", code, rot)
	}
	newLink := rot["id"].(string)
	if _, look := getJSON(t, ts.URL+"/api/join-link/"+link); look["ok"] != false {
		t.Fatalf("rotated-out link should be closed: %v", look)
	}
	if _, look := getJSON(t, ts.URL+"/api/join-link/"+newLink); look["ok"] != true {
		t.Fatalf("successor should be open: %v", look)
	}
	_, list := modAdminGet(t, ts.URL+"/api/admin/join-links", tokAdm)
	links := list["links"].([]any)
	if len(links) != 2 || links[0].(map[string]any)["id"] != newLink || links[0].(map[string]any)["label"] != "newsletter" ||
		links[1].(map[string]any)["pending"].(float64) != 1 {
		t.Fatalf("list after rotate: %v", links)
	}
	if code, _ := modAdminPost(t, ts.URL+"/api/admin/join-requests/"+k["id"].(string)+"/approve", tokAdm, `{}`); code != 200 {
		t.Fatalf("approving a rotated-out link's request: %d", code)
	}

	if code, _ := modAdminPost(t, ts.URL+"/api/admin/join-links/"+newLink+"/revoke", tokAdm, `{}`); code != 200 {
		t.Fatalf("revoke: %d", code)
	}
	if code, _ := modAdminPost(t, ts.URL+"/api/admin/join-links/"+newLink+"/revoke", tokAdm, `{}`); code != 404 {
		t.Fatalf("second revoke should be 404, got %d", code)
	}
	assertAudit(t, srv, "joinlink.revoked")
}

// Banned keys never reach the queue, and a key banned after knocking can't be
// approved in.
func TestJoinLinkBans(t *testing.T) {
	ts, srv := newTestServer(t)
	tokAdm, uidAdm, link := newJoinLink(t, ts.URL, srv, `{"label":"newsletter"}`)
	srv.db.addBan("pub-banned", "", uidAdm)
	if code, _ := knock(t, ts.URL+"/api/join-link/"+link+"/knock", "203.0.113.1", knockBody("pub-banned", uidAdm)); code != 403 {
		t.Fatalf("banned knock should be 403, got %d", code)
	}
	_, k := knock(t, ts.URL+"/api/join-link/"+link+"/knock", "203.0.113.2", knockBody("pub-later", uidAdm))
	srv.db.addBan("pub-later", "", uidAdm)
	if code, _ := modAdminPost(t, ts.URL+"/api/admin/join-requests/"+k["id"].(string)+"/approve", tokAdm, `{}`); code != 409 {
		t.Fatalf("approving a banned key should be 409, got %d", code)
	}
	// An existing member's key can't knock its way into a second account.
	if code, _ := knock(t, ts.URL+"/api/join-link/"+link+"/knock", "203.0.113.3", knockBody("pub-Root", uidAdm)); code != 409 {
		t.Fatalf("member's key should be 409, got %d", code)
	}
}

// Knocks are braked per IP (the last X-Forwarded-For hop) and per link.
func TestJoinLinkRateLimit(t *testing.T) {
	ts, srv := newTestServer(t)
	_, uidAdm, link := newJoinLink(t, ts.URL, srv, `{"label":"newsletter"}`)
	for i := 0; i < 5; i++ {
		// A client-supplied first hop must not buy a fresh bucket.
		ip := fmt.Sprintf("10.0.0.%d, 198.51.100.7", i)
		if code, out := knock(t, ts.URL+"/api/join-link/"+link+"/knock", ip, knockBody(fmt.Sprintf("pub-%d", i), uidAdm)); code != 200 {
			t.Fatalf("knock %d: %d %v", i, code, out)
		}
	}
	if code, _ := knock(t, ts.URL+"/api/join-link/"+link+"/knock", "10.0.0.9, 198.51.100.7", knockBody("pub-x", uidAdm)); code != 429 {
		t.Fatalf("6th knock from one IP should be 429, got %d", code)
	}
	if code, _ := knock(t, ts.URL+"/api/join-link/"+link+"/knock", "198.51.100.8", knockBody("pub-y", uidAdm)); code != 200 {
		t.Fatalf("another IP should still knock, got %d", code)
	}
}

func TestKnockBucketIPv6(t *testing.T) {
	r1, _ := http.NewRequest("GET", "/", nil)
	r1.Header.Set("X-Forwarded-For", "2001:db8:abcd:12ff::1")
	r2, _ := http.NewRequest("GET", "/", nil)
	r2.Header.Set("X-Forwarded-For", "2001:db8:abcd:1200::99")
	if knockBucket(r1) != knockBucket(r2) {
		t.Fatalf("one /56 should share a bucket: %q vs %q", knockBucket(r1), knockBucket(r2))
	}
}

func assertAudit(t *testing.T, srv *Server, action string) {
	t.Helper()
	var n int
	srv.db.sql.QueryRow("SELECT COUNT(*) FROM audit_log WHERE action = ?", action).Scan(&n)
	if n == 0 {
		t.Fatalf("no %q audit entry", action)
	}
}

// Removing a member clears the request that let them in, so its status poll
// stops answering "approved" for a dead account.
func TestJoinLinkRemovalClearsRequest(t *testing.T) {
	ts, srv := newTestServer(t)
	tokAdm, uidAdm, link := newJoinLink(t, ts.URL, srv, `{"label":"newsletter"}`)
	_, k := knock(t, ts.URL+"/api/join-link/"+link+"/knock", "203.0.113.1", knockBody("pub-sam", uidAdm))
	_, ap := modAdminPost(t, ts.URL+"/api/admin/join-requests/"+k["id"].(string)+"/approve", tokAdm, `{}`)
	if err := srv.db.removeUser(ap["user_id"].(string)); err != nil {
		t.Fatal(err)
	}
	if code, _ := getJSON(t, ts.URL+"/api/join-request?token="+k["token"].(string)); code != 404 {
		t.Fatalf("removed member's request should be gone, got %d", code)
	}
}

// One pending request per keypair, enforced by the index even if the
// application check is raced.
func TestJoinLinkPendingKeyUnique(t *testing.T) {
	_, srv := newTestServer(t)
	if _, _, err := srv.db.createJoinRequest("l", "pub-twin", nil); err != nil {
		t.Fatal(err)
	}
	if _, _, err := srv.db.createJoinRequest("l", "pub-twin", nil); err == nil {
		t.Fatal("a second pending request for the same key should fail")
	}
}

// The open-link page is the join page under its own path, kept off /join/*
// so the native apps' universal links don't swallow a link they can't knock on.
func TestAskPageServesJoinPage(t *testing.T) {
	ts, _ := newTestServer(t)
	resp, err := http.Get(ts.URL + "/ask")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	body := new(strings.Builder)
	_, _ = io.Copy(body, resp.Body)
	if resp.StatusCode != 200 || !strings.Contains(body.String(), "/static/join.js") || !strings.Contains(body.String(), `id="knock-tpl"`) {
		t.Fatalf("GET /ask: %d", resp.StatusCode)
	}
}

// The join push says nothing sealed: no name, no note, just that people wait.
func TestJoinNoticeText(t *testing.T) {
	title, body := joinNoticeText("Riverside Runners", 1)
	if title != "Someone asked to join Riverside Runners" || body != "Open the Admin app to let them in." {
		t.Fatalf("one: %q / %q", title, body)
	}
	title, body = joinNoticeText("Riverside Runners", 1204)
	if title != "People asked to join Riverside Runners" || body != "1,204 people are waiting. Open the Admin app to let them in." {
		t.Fatalf("many: %q / %q", title, body)
	}
}

// One push per quiet window, however many knock.
func TestJoinPushThrottled(t *testing.T) {
	_, srv := newTestServer(t)
	if !srv.pushJoinNotice() {
		t.Fatal("first notice should send")
	}
	if srv.pushJoinNotice() {
		t.Fatal("a second notice inside the window should be throttled")
	}
	srv.joinPush.requests.mu.Lock()
	srv.joinPush.requests.last = time.Now().Add(-joinPushCooldown - time.Second)
	srv.joinPush.requests.mu.Unlock()
	if !srv.pushJoinNotice() {
		t.Fatal("after the window it sends again")
	}
}
