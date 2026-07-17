package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// newTestServer seeds a team with one owner and returns the httptest server,
// the Server (for direct DB access), the owner's bearer token, and the team
// private key for opening sealed blobs in assertions.
func newTestServer(t *testing.T) (*httptest.Server, *Server, string, []byte) {
	t.Helper()
	db, err := openDB(filepath.Join(t.TempDir(), "test.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	s := &Server{db: db, pages: map[string][]byte{}, baseHost: "acme.letsjelly.test"}
	pub, priv, err := newTeamKeypair()
	if err != nil {
		t.Fatal(err)
	}
	s.setConfig("team_pub", pub)
	s.setConfig("team_name", "ACME Tools")
	s.setConfig("inbound_token_hash", hashToken("webhook-secret"))
	if _, err := db.Exec(`INSERT INTO mailboxes(name,slug,is_default) VALUES('Inbox','inbox',1)`); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(`INSERT INTO account_addresses(email,name) VALUES('support@acme.test','Support')`); err != nil {
		t.Fatal(err)
	}
	tok := "owner-token"
	if _, err := s.createMember("Sarah Chen", "sarah@acme.test", "owner", tok, now()); err != nil {
		t.Fatal(err)
	}
	ts := httptest.NewServer(s.handler())
	t.Cleanup(ts.Close)
	return ts, s, tok, priv
}

func postJSON(t *testing.T, url, token string, body any) *http.Response {
	t.Helper()
	b, _ := json.Marshal(body)
	req, _ := http.NewRequest("POST", url, bytes.NewReader(b))
	req.Header.Set("Content-Type", "application/json")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	return resp
}

func getJSON(t *testing.T, url, token string, out any) {
	t.Helper()
	req, _ := http.NewRequest("GET", url, nil)
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		t.Fatalf("GET %s: %d", url, resp.StatusCode)
	}
	if err := json.NewDecoder(resp.Body).Decode(out); err != nil {
		t.Fatal(err)
	}
}

func postmarkPayload(messageID, inReplyTo, references, from, subject, text string) string {
	headers := fmt.Sprintf(`[{"Name":"Message-ID","Value":"<%s>"}`, messageID)
	if inReplyTo != "" {
		headers += fmt.Sprintf(`,{"Name":"In-Reply-To","Value":"<%s>"}`, inReplyTo)
	}
	if references != "" {
		headers += fmt.Sprintf(`,{"Name":"References","Value":"%s"}`, references)
	}
	headers += "]"
	return fmt.Sprintf(`{
		"FromFull":{"Email":"%s","Name":"Carlos Mendez"},
		"ToFull":[{"Email":"support@acme.test","Name":"Support"}],
		"Subject":"%s",
		"MessageID":"pm-uuid-%s",
		"Date":"Mon, 2 Jun 2025 09:12:45 +0000",
		"TextBody":"%s",
		"HtmlBody":"<p>%s</p>",
		"Headers":%s
	}`, from, subject, messageID, text, text, headers)
}

func postWebhook(t *testing.T, ts *httptest.Server, payload string) int {
	t.Helper()
	resp, err := http.Post(ts.URL+"/api/inbound/postmark?token=webhook-secret", "application/json", strings.NewReader(payload))
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	return resp.StatusCode
}

func TestWebhookRequiresToken(t *testing.T) {
	ts, _, _, _ := newTestServer(t)
	resp, _ := http.Post(ts.URL+"/api/inbound/postmark?token=wrong", "application/json",
		strings.NewReader(postmarkPayload("m1@x", "", "", "a@b.c", "Hi", "hello")))
	if resp.StatusCode != 401 {
		t.Fatalf("wrong webhook token: got %d want 401", resp.StatusCode)
	}
}

func TestInboundThreading(t *testing.T) {
	ts, s, _, priv := newTestServer(t)

	if code := postWebhook(t, ts, postmarkPayload("m1@ext", "", "", "carlos@construccion.test", "New hammer?", "Is there a new model")); code != 200 {
		t.Fatalf("first inbound: %d", code)
	}
	var convCount, msgCount int
	s.db.QueryRow(`SELECT COUNT(*) FROM conversations`).Scan(&convCount)
	s.db.QueryRow(`SELECT COUNT(*) FROM messages`).Scan(&msgCount)
	if convCount != 1 || msgCount != 1 {
		t.Fatalf("after first inbound: %d conversations, %d messages", convCount, msgCount)
	}

	// A duplicate Message-ID is a silent no-op.
	postWebhook(t, ts, postmarkPayload("m1@ext", "", "", "carlos@construccion.test", "New hammer?", "Is there a new model"))
	s.db.QueryRow(`SELECT COUNT(*) FROM messages`).Scan(&msgCount)
	if msgCount != 1 {
		t.Fatalf("duplicate message-id ingested: %d messages", msgCount)
	}

	// In-Reply-To threads into the same conversation.
	postWebhook(t, ts, postmarkPayload("m2@ext", "m1@ext", "", "carlos@construccion.test", "Re: New hammer?", "any news"))
	s.db.QueryRow(`SELECT COUNT(*) FROM conversations`).Scan(&convCount)
	if convCount != 1 {
		t.Fatalf("In-Reply-To did not thread: %d conversations", convCount)
	}

	// References fallback (no In-Reply-To) threads too.
	postWebhook(t, ts, postmarkPayload("m3@ext", "", "<zzz@nowhere> <m1@ext>", "carlos@construccion.test", "Re: New hammer?", "bump"))
	s.db.QueryRow(`SELECT COUNT(*) FROM conversations`).Scan(&convCount)
	if convCount != 1 {
		t.Fatalf("References did not thread: %d conversations", convCount)
	}

	// No subject-based threading: same subject, no headers → new conversation.
	postWebhook(t, ts, postmarkPayload("m4@ext", "", "", "carlos@construccion.test", "New hammer?", "separate thread"))
	s.db.QueryRow(`SELECT COUNT(*) FROM conversations`).Scan(&convCount)
	if convCount != 2 {
		t.Fatalf("subject must not thread: %d conversations", convCount)
	}

	// Content is sealed — the DB never holds the body plaintext, but the team
	// private key opens it.
	var sealed string
	s.db.QueryRow(`SELECT sealed FROM messages WHERE message_id='m1@ext'`).Scan(&sealed)
	if strings.Contains(sealed, "hammer") {
		t.Fatal("message stored in plaintext")
	}
	pt, err := openSealed(priv, sealed)
	if err != nil {
		t.Fatalf("open sealed message: %v", err)
	}
	var msg sealedMessage
	json.Unmarshal(pt, &msg)
	if msg.From.Email != "carlos@construccion.test" || !strings.Contains(msg.Text, "new model") {
		t.Fatalf("sealed payload wrong: %+v", msg)
	}

	// A contact was created with a sealed name.
	var email, nameSealed string
	if err := s.db.QueryRow(`SELECT email, name_sealed FROM contacts WHERE email='carlos@construccion.test'`).
		Scan(&email, &nameSealed); err != nil {
		t.Fatal("contact not created")
	}
	if strings.Contains(nameSealed, "Carlos") {
		t.Fatal("contact name stored in plaintext")
	}
}

func TestInboundReopensArchivedNotTrash(t *testing.T) {
	ts, s, tok, _ := newTestServer(t)
	postWebhook(t, ts, postmarkPayload("a1@ext", "", "", "diane@probuilders.test", "Portable hole", "it bounced"))
	var convID int64
	s.db.QueryRow(`SELECT id FROM conversations`).Scan(&convID)

	// Archived + new reply → reopens.
	postJSON(t, fmt.Sprintf("%s/api/conversations/%d/status", ts.URL, convID), tok, map[string]string{"status": "archived"}).Body.Close()
	postWebhook(t, ts, postmarkPayload("a2@ext", "a1@ext", "", "diane@probuilders.test", "Re: Portable hole", "still bouncing"))
	var status string
	s.db.QueryRow(`SELECT status FROM conversations WHERE id=?`, convID).Scan(&status)
	if status != "open" {
		t.Fatalf("archived conversation should reopen on inbound, got %q", status)
	}

	// Trashed + new reply → fresh conversation, trash stays trash.
	postJSON(t, fmt.Sprintf("%s/api/conversations/%d/status", ts.URL, convID), tok, map[string]string{"status": "trash"}).Body.Close()
	postWebhook(t, ts, postmarkPayload("a3@ext", "a2@ext", "", "diane@probuilders.test", "Re: Portable hole", "hello?"))
	var convCount int
	s.db.QueryRow(`SELECT COUNT(*) FROM conversations`).Scan(&convCount)
	s.db.QueryRow(`SELECT status FROM conversations WHERE id=?`, convID).Scan(&status)
	if convCount != 2 || status != "trash" {
		t.Fatalf("reply into trash must start fresh: %d conversations, original %q", convCount, status)
	}
}

func TestRulesApplyAtIngest(t *testing.T) {
	ts, s, _, _ := newTestServer(t)
	res, _ := s.db.Exec(`INSERT INTO labels(name,color) VALUES('Legal','grape')`)
	labelID, _ := res.LastInsertId()
	res, _ = s.db.Exec(`INSERT INTO rules(description,condition_operator,active,action_add_label_id,action_assign_member_id,created_at)
		VALUES('legal mail','all_conditions',1,?,1,?)`, labelID, now())
	ruleID, _ := res.LastInsertId()
	s.db.Exec(`INSERT INTO rule_conditions(rule_id,criteria_type,criteria_value,match_mode) VALUES(?,?,?,?)`,
		ruleID, "any_address", "lawfirm.test", "contains")

	postWebhook(t, ts, postmarkPayload("l1@ext", "", "", "bob@lawfirm.test", "Fire incident", "about the fire"))

	var n int
	s.db.QueryRow(`SELECT COUNT(*) FROM conversation_labels WHERE label_id=?`, labelID).Scan(&n)
	if n != 1 {
		t.Fatal("label rule did not apply")
	}
	s.db.QueryRow(`SELECT COUNT(*) FROM assignments WHERE member_id=1`).Scan(&n)
	if n != 1 {
		t.Fatal("assign rule did not apply")
	}
	// Non-matching mail is untouched.
	postWebhook(t, ts, postmarkPayload("l2@ext", "", "", "jenny@diycentral.test", "Hinges", "squeaky"))
	s.db.QueryRow(`SELECT COUNT(*) FROM conversation_labels WHERE label_id=?`, labelID).Scan(&n)
	if n != 1 {
		t.Fatal("rule applied to non-matching mail")
	}
}

func TestSpamRuleAndSubjectCondition(t *testing.T) {
	ts, s, _, _ := newTestServer(t)
	res, _ := s.db.Exec(`INSERT INTO rules(description,condition_operator,active,action_mark_spam,created_at)
		VALUES('crypto spam','all_conditions',1,1,?)`, now())
	ruleID, _ := res.LastInsertId()
	s.db.Exec(`INSERT INTO rule_conditions(rule_id,criteria_type,criteria_value,match_mode) VALUES(?,?,?,?)`,
		ruleID, "subject_contains", "winner", "contains")
	postWebhook(t, ts, postmarkPayload("s1@ext", "", "", "spam@spam.test", "You are a WINNER", "claim your prize"))
	var status string
	s.db.QueryRow(`SELECT status FROM conversations`).Scan(&status)
	if status != "spam" {
		t.Fatalf("spam rule: got %q", status)
	}
}

func TestConversationViewsAndActions(t *testing.T) {
	ts, s, tok, _ := newTestServer(t)
	postWebhook(t, ts, postmarkPayload("v1@ext", "", "", "a@one.test", "One", "first"))
	postWebhook(t, ts, postmarkPayload("v2@ext", "", "", "b@two.test", "Two", "second"))

	var out struct {
		Conversations []conversationRow `json:"conversations"`
	}
	getJSON(t, ts.URL+"/api/conversations?view=inbox", tok, &out)
	if len(out.Conversations) != 2 {
		t.Fatalf("inbox: %d rows", len(out.Conversations))
	}
	if !out.Conversations[0].Unread || out.Conversations[0].Contact == nil {
		t.Fatalf("row missing unread/contact: %+v", out.Conversations[0])
	}

	convID := out.Conversations[1].ID // "One"
	// I got this.
	postJSON(t, fmt.Sprintf("%s/api/conversations/%d/assign", ts.URL, convID), tok,
		map[string]any{"member_id": 1, "on": true}).Body.Close()
	// Read.
	postJSON(t, fmt.Sprintf("%s/api/conversations/%d/read", ts.URL, convID), tok, map[string]any{}).Body.Close()
	// Archive the other.
	postJSON(t, fmt.Sprintf("%s/api/conversations/%d/status", ts.URL, out.Conversations[0].ID), tok,
		map[string]string{"status": "archived"}).Body.Close()

	getJSON(t, ts.URL+"/api/conversations?view=inbox", tok, &out)
	if len(out.Conversations) != 1 {
		t.Fatalf("inbox after archive: %d rows", len(out.Conversations))
	}
	row := out.Conversations[0]
	if row.ID != convID || len(row.AssigneeIDs) != 1 || row.AssigneeIDs[0] != 1 || row.Unread {
		t.Fatalf("claim/read state wrong: %+v", row)
	}
	getJSON(t, ts.URL+"/api/conversations?view=all", tok, &out)
	if len(out.Conversations) != 2 {
		t.Fatalf("all mail: %d rows", len(out.Conversations))
	}
	var kind string
	s.db.QueryRow(`SELECT kind FROM activities WHERE conversation_id=? AND kind IN ('claimed','assigned')`, convID).Scan(&kind)
	if kind != "claimed" {
		t.Fatalf("self-assign should log 'claimed', got %q", kind)
	}
}

func TestReplyStoresSealedAndThreads(t *testing.T) {
	ts, s, tok, priv := newTestServer(t)
	postWebhook(t, ts, postmarkPayload("r1@ext", "", "", "carlos@construccion.test", "Hammer", "question"))
	var convID int64
	s.db.QueryRow(`SELECT id FROM conversations`).Scan(&convID)

	// Fake Postmark: capture the outbound payload.
	var captured postmarkOutbound
	fake := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		json.NewDecoder(r.Body).Decode(&captured)
		w.Write([]byte(`{"MessageID":"x"}`))
	}))
	defer fake.Close()
	old := postmarkAPI
	postmarkAPI = fake.URL
	defer func() { postmarkAPI = old }()
	s.postmarkToken = "fake-token"

	sealed, _ := sealJSON(s.teamPub(), sealedMessage{Subject: "Re: Hammer", HTML: "<p>Soon!</p>", From: emailAddr{Email: "support@acme.test"}})
	resp := postJSON(t, fmt.Sprintf("%s/api/conversations/%d/reply", ts.URL, convID), tok, map[string]any{
		"from_address_id": 1,
		"to":              []emailAddr{{Email: "carlos@construccion.test"}},
		"subject":         "Re: Hammer",
		"html":            "<p>Soon!</p>",
		"sealed":          sealed,
	})
	if resp.StatusCode != 200 {
		t.Fatalf("reply: %d", resp.StatusCode)
	}
	resp.Body.Close()

	if captured.To != "carlos@construccion.test" || !strings.Contains(captured.From, "support@acme.test") {
		t.Fatalf("relay payload wrong: %+v", captured)
	}
	var inReplyTo, references string
	for _, h := range captured.Headers {
		if h.Name == "In-Reply-To" {
			inReplyTo = h.Value
		}
		if h.Name == "References" {
			references = h.Value
		}
	}
	if inReplyTo != "<r1@ext>" || !strings.Contains(references, "<r1@ext>") {
		t.Fatalf("threading headers wrong: in-reply-to=%q references=%q", inReplyTo, references)
	}

	// Stored copy is the client's sealed blob; a further inbound reply to our
	// outbound message-id threads back into the conversation.
	var stored string
	var outboundMsgID string
	s.db.QueryRow(`SELECT sealed, message_id FROM messages WHERE inbound=0`).Scan(&stored, &outboundMsgID)
	if stored != sealed {
		t.Fatal("server did not store the client-sealed copy verbatim")
	}
	if pt, err := openSealed(priv, stored); err != nil || !strings.Contains(string(pt), "Soon!") {
		t.Fatalf("sealed reply unreadable: %v", err)
	}
	postWebhook(t, ts, postmarkPayload("r2@ext", outboundMsgID, "", "carlos@construccion.test", "Re: Hammer", "thanks"))
	var convCount int
	s.db.QueryRow(`SELECT COUNT(*) FROM conversations`).Scan(&convCount)
	if convCount != 1 {
		t.Fatalf("reply-to-outbound did not thread: %d conversations", convCount)
	}
}

func TestMembershipInviteFlow(t *testing.T) {
	ts, _, tok, _ := newTestServer(t)
	resp := postJSON(t, ts.URL+"/api/invites", tok, map[string]string{"email": "mike@acme.test", "role": "member"})
	var inv struct {
		Token string `json:"token"`
		Path  string `json:"path"`
	}
	json.NewDecoder(resp.Body).Decode(&inv)
	resp.Body.Close()
	if inv.Token == "" {
		t.Fatal("no invite token")
	}
	resp = postJSON(t, ts.URL+"/api/join", "", map[string]string{"token": inv.Token, "name": "Mike Rodriguez", "email": "mike@acme.test"})
	var joined struct {
		MemberToken string `json:"member_token"`
	}
	json.NewDecoder(resp.Body).Decode(&joined)
	resp.Body.Close()
	if joined.MemberToken == "" {
		t.Fatal("join did not mint a member token")
	}
	// The new token works; the invite is single-use.
	var boot map[string]any
	getJSON(t, ts.URL+"/api/boot", joined.MemberToken, &boot)
	resp = postJSON(t, ts.URL+"/api/join", "", map[string]string{"token": inv.Token, "name": "Again", "email": "again@x.test"})
	if resp.StatusCode != 404 {
		t.Fatalf("invite reuse: got %d want 404", resp.StatusCode)
	}
	resp.Body.Close()
	// Plain members can't mint invites.
	resp = postJSON(t, ts.URL+"/api/invites", joined.MemberToken, map[string]string{"email": "x@x.test"})
	if resp.StatusCode != 401 {
		t.Fatalf("member minted invite: %d", resp.StatusCode)
	}
	resp.Body.Close()
}

func TestAuthRequired(t *testing.T) {
	ts, _, _, _ := newTestServer(t)
	for _, path := range []string{"/api/boot", "/api/conversations", "/api/conversations/1", "/api/attachments/1", "/api/rules"} {
		resp, _ := http.Get(ts.URL + path)
		if resp.StatusCode != 401 {
			t.Fatalf("GET %s without token: %d", path, resp.StatusCode)
		}
		resp.Body.Close()
	}
}

func TestDemoIngest(t *testing.T) {
	_, s, _, _ := newTestServer(t)
	// Fresh DB for the demo (the seeded owner/mailbox would collide).
	db, err := openDB(filepath.Join(t.TempDir(), "demo.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	s = &Server{db: db, baseHost: "acme-tools.letsjelly.test"}

	raw, err := os.ReadFile("testdata/demo/demo-team-sample.json")
	if err != nil {
		t.Fatal(err)
	}
	var d demoFile
	if err := json.Unmarshal(raw, &d); err != nil {
		t.Fatal(err)
	}
	priv, links, err := s.buildDemo(&d)
	if err != nil {
		t.Fatal(err)
	}
	if len(links) != 4 {
		t.Fatalf("expected 4 member links, got %d", len(links))
	}
	counts := map[string]int{}
	for _, table := range []string{"conversations", "messages", "contacts", "members", "comments", "assignments", "activities"} {
		var n int
		s.db.QueryRow(`SELECT COUNT(*) FROM ` + table).Scan(&n)
		counts[table] = n
	}
	if counts["conversations"] != 8 || counts["members"] != 4 {
		t.Fatalf("unexpected counts: %+v", counts)
	}
	if counts["messages"] < 15 || counts["contacts"] < 9 {
		t.Fatalf("unexpected counts: %+v", counts)
	}
	// Every subject opens with the team private key and none is stored bare.
	rows, _ := s.db.Query(`SELECT subject_sealed FROM conversations`)
	defer rows.Close()
	opened := 0
	for rows.Next() {
		var sealed string
		rows.Scan(&sealed)
		pt, err := openSealed(priv, sealed)
		if err != nil {
			t.Fatalf("subject %d unreadable: %v", opened, err)
		}
		var v struct {
			Subject string `json:"subject"`
		}
		json.Unmarshal(pt, &v)
		if v.Subject == "" {
			t.Fatal("empty decrypted subject")
		}
		opened++
	}
	if opened != 8 {
		t.Fatalf("opened %d subjects", opened)
	}
	// The fixture's ignore event landed: Sarah ignored the portable-hole thread.
	var n int
	s.db.QueryRow(`SELECT COUNT(*) FROM ignores`).Scan(&n)
	if n == 0 {
		t.Fatal("ignore events not imported")
	}
}

// Demo members with an avatar_path get a sealed avatar, like setup-demo.rb's
// File.open branch (avatar_set members need the network, so they're skipped
// when demoAvatarClient is nil — as it is under test).
func TestDemoAvatars(t *testing.T) {
	db, err := openDB(filepath.Join(t.TempDir(), "demo.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	s := &Server{db: db, baseHost: "bluth.letsjelly.test"}

	raw, err := os.ReadFile("testdata/demo/arrested-development.json")
	if err != nil {
		t.Fatal(err)
	}
	var d demoFile
	if err := json.Unmarshal(raw, &d); err != nil {
		t.Fatal(err)
	}
	d.fixtureDir = "testdata/demo"
	priv, _, err := s.buildDemo(&d)
	if err != nil {
		t.Fatal(err)
	}
	var got, want int
	for _, tm := range d.TeamMembers {
		if tm.AvatarPath != "" {
			want++
		}
	}
	s.db.QueryRow(`SELECT COUNT(*) FROM avatars`).Scan(&got)
	if want == 0 || got != want {
		t.Fatalf("avatars: got %d rows, want %d (one per avatar_path member)", got, want)
	}
	// Stored sealed, and it opens back to the fixture image bytes.
	var blob []byte
	s.db.QueryRow(`SELECT a.sealed_bytes FROM avatars a JOIN members m ON m.id=a.member_id ORDER BY m.id LIMIT 1`).Scan(&blob)
	pt, err := openSealed(priv, b64url(blob))
	if err != nil {
		t.Fatalf("avatar unreadable with team key: %v", err)
	}
	disk, _ := os.ReadFile("testdata/demo/files/" + filepath.Base(d.TeamMembers[0].AvatarPath))
	if len(pt) == 0 || string(pt) != string(disk) {
		t.Fatal("decrypted avatar differs from the fixture image")
	}
}

// TestWriteInteropVector regenerates test/interop/seal-vector.json when
// JELLY_WRITE_VECTOR=1 — the fixture both this suite (TestInteropVector) and
// the Node suite (test/crypto-interop.test.mjs) pin the ECIES wire format
// against. Committed output; normal runs skip.
func TestWriteInteropVector(t *testing.T) {
	if os.Getenv("JELLY_WRITE_VECTOR") != "1" {
		t.Skip("set JELLY_WRITE_VECTOR=1 to regenerate the committed vector")
	}
	pub, priv, err := newTeamKeypair()
	if err != nil {
		t.Fatal(err)
	}
	plaintext := `{"subject":"Interop check ✓","text":"sealed in Go, opened in the browser"}`
	sealed, err := sealBytes(pub, []byte(plaintext))
	if err != nil {
		t.Fatal(err)
	}
	out, _ := json.MarshalIndent(map[string]string{
		"privPkcs8": b64url(priv),
		"pub":       pub,
		"sealed":    sealed,
		"plaintext": plaintext,
	}, "", "  ")
	if err := os.WriteFile("test/interop/seal-vector.json", append(out, '\n'), 0o644); err != nil {
		t.Fatal(err)
	}
}
