package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
)

func TestSupportShareGrantFlow(t *testing.T) {
	ts, s, tok, teamPriv := newTestServer(t)
	postWebhook(t, ts, postmarkPayload("sg1@ext", "", "", "carlos@construccion.test", "Broken hammer", "the head fell off"))
	var convID int64
	s.db.QueryRow(`SELECT id FROM conversations`).Scan(&convID)

	// Without a configured support key, sharing is off.
	resp := postJSON(t, fmt.Sprintf("%s/api/conversations/%d/share-support", ts.URL, convID), tok,
		map[string]any{"sealed": "x", "expires_at": now() + 3600_000})
	if resp.StatusCode != 400 {
		t.Fatalf("share without support_pub: %d", resp.StatusCode)
	}
	resp.Body.Close()

	// The vendor mints a support keypair; the team is configured with the
	// public half only.
	supportPub, supportPriv, err := newTeamKeypair()
	if err != nil {
		t.Fatal(err)
	}
	s.setConfig("support_pub", supportPub)

	// The member's browser re-seals the conversation to the support key.
	exp := now() + 24*3600_000
	bundle := map[string]any{
		"v": 1, "team": "ACME Tools", "conversation_id": convID,
		"shared_by": map[string]string{"name": "Sarah Chen", "email": "sarah@acme.test"},
		"exp":       exp,
		"subject":   "Broken hammer",
		"note":      "rule didn't fire on this one",
		"messages": []map[string]any{
			{"inbound": true, "who": "Carlos Mendez", "at": now(), "text": "the head fell off"},
		},
	}
	sealed, err := sealJSON(supportPub, bundle)
	if err != nil {
		t.Fatal(err)
	}

	// Expiry validation: past and >30d are rejected.
	for _, bad := range []int64{now() - 1000, now() + maxShareTTL + 3600_000} {
		resp = postJSON(t, fmt.Sprintf("%s/api/conversations/%d/share-support", ts.URL, convID), tok,
			map[string]any{"sealed": sealed, "expires_at": bad})
		if resp.StatusCode != 400 {
			t.Fatalf("bad expiry %d accepted: %d", bad, resp.StatusCode)
		}
		resp.Body.Close()
	}

	resp = postJSON(t, fmt.Sprintf("%s/api/conversations/%d/share-support", ts.URL, convID), tok,
		map[string]any{"sealed": sealed, "expires_at": exp})
	if resp.StatusCode != 200 {
		t.Fatalf("share: %d", resp.StatusCode)
	}
	var created struct {
		ID int64 `json:"id"`
	}
	json.NewDecoder(resp.Body).Decode(&created)
	resp.Body.Close()

	// Stored opaque: no plaintext leaks into the row.
	var stored string
	s.db.QueryRow(`SELECT sealed FROM support_shares WHERE id=?`, created.ID).Scan(&stored)
	if strings.Contains(stored, "hammer") || strings.Contains(stored, "Carlos") {
		t.Fatal("share bundle stored in plaintext")
	}
	// The grant is in the team's activity trail.
	var kind string
	s.db.QueryRow(`SELECT kind FROM activities WHERE conversation_id=? AND kind='shared_with_support'`, convID).Scan(&kind)
	if kind == "" {
		t.Fatal("grant not logged in activity trail")
	}
	// Listed for the UI.
	var list struct {
		Shares []struct {
			ID      int64 `json:"id"`
			Expired bool  `json:"expired"`
		} `json:"shares"`
	}
	getJSON(t, fmt.Sprintf("%s/api/conversations/%d/shares", ts.URL, convID), tok, &list)
	if len(list.Shares) != 1 || list.Shares[0].Expired {
		t.Fatalf("shares list: %+v", list.Shares)
	}

	// Vendor side: ONLY the support private key opens it; the team key can't.
	if _, err := openSealed(teamPriv, stored); err == nil {
		t.Fatal("team key opened a support bundle — sealing is wrong")
	}
	pt, err := openSealed(supportPriv, stored)
	if err != nil {
		t.Fatalf("support key failed to open the bundle: %v", err)
	}
	var got supportBundle
	if err := json.Unmarshal(pt, &got); err != nil {
		t.Fatal(err)
	}
	if got.Subject != "Broken hammer" || got.Exp != exp || len(got.Messages) != 1 ||
		!strings.Contains(got.Messages[0].Text, "head fell off") {
		t.Fatalf("bundle round-trip: %+v", got)
	}

	// Revoke deletes the blob and logs it.
	dreq, _ := http.NewRequest("DELETE", fmt.Sprintf("%s/api/support/shares/%d", ts.URL, created.ID), nil)
	dreq.Header.Set("Authorization", "Bearer "+tok)
	dresp, err := http.DefaultClient.Do(dreq)
	if err != nil {
		t.Fatal(err)
	}
	if dresp.StatusCode != 200 {
		t.Fatalf("revoke: %d", dresp.StatusCode)
	}
	dresp.Body.Close()
	var n int
	s.db.QueryRow(`SELECT COUNT(*) FROM support_shares`).Scan(&n)
	if n != 0 {
		t.Fatal("revoke did not delete the bundle")
	}
	s.db.QueryRow(`SELECT COUNT(*) FROM activities WHERE kind='support_share_revoked'`).Scan(&n)
	if n != 1 {
		t.Fatal("revocation not logged")
	}
}

func TestWelcomeConversationOnSetup(t *testing.T) {
	db, err := openDB(filepath.Join(t.TempDir(), "fresh.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	s := &Server{db: db, pages: map[string][]byte{}, baseHost: "fresh.letsjelly.test"}
	s.setConfig("team_name", "Fresh Team")
	s.setConfig("setup_token_hash", hashToken("setup-secret"))
	db.Exec(`INSERT INTO mailboxes(name,slug,is_default) VALUES('Inbox','inbox',1)`)
	ts := httptest.NewServer(s.handler())
	defer ts.Close()

	// The owner's browser generates the team keypair; the test plays browser.
	pub, priv, _ := newTeamKeypair()
	resp := postJSON(t, ts.URL+"/api/setup", "", map[string]string{
		"token": "setup-secret", "team_pub": pub, "name": "Owner", "email": "owner@fresh.test",
	})
	if resp.StatusCode != 200 {
		t.Fatalf("setup: %d", resp.StatusCode)
	}
	resp.Body.Close()

	// The welcome conversation arrived through the real pipeline, sealed.
	var convCount int
	s.db.QueryRow(`SELECT COUNT(*) FROM conversations`).Scan(&convCount)
	if convCount != 1 {
		t.Fatalf("expected the welcome conversation, got %d conversations", convCount)
	}
	var subjectSealed string
	s.db.QueryRow(`SELECT subject_sealed FROM conversations`).Scan(&subjectSealed)
	pt, err := openSealed(priv, subjectSealed)
	if err != nil || !strings.Contains(string(pt), "Welcome to Jelly") {
		t.Fatalf("welcome subject: %v %s", err, pt)
	}
	var n int
	s.db.QueryRow(`SELECT COUNT(*) FROM contacts WHERE email='support@letsjelly.com'`).Scan(&n)
	if n != 1 {
		t.Fatal("vendor support address did not become a contact")
	}
	if s.getConfig("welcome_sent") != "1" {
		t.Fatal("welcome_sent flag not set")
	}
}

func TestSupportStatusWalker(t *testing.T) {
	dir := t.TempDir()
	for i, name := range []string{"Alpha Co", "Beta Co"} {
		db, err := openDB(filepath.Join(dir, fmt.Sprintf("team%d.letsjelly.test.db", i)))
		if err != nil {
			t.Fatal(err)
		}
		s := &Server{db: db, baseHost: fmt.Sprintf("team%d.letsjelly.test", i)}
		s.setConfig("team_name", name)
		s.setConfig("host", s.baseHost)
		pub, _, _ := newTeamKeypair()
		s.setConfig("team_pub", pub)
		db.Exec(`INSERT INTO mailboxes(name,slug,is_default) VALUES('Inbox','inbox',1)`)
		s.createMember("Owner", fmt.Sprintf("o%d@x.test", i), "owner", randomToken(), now())
		s.ingestInbound(&inboundEmail{
			MessageID: fmt.Sprintf("w%d@ext", i),
			From:      emailAddr{Email: "c@x.test"}, Subject: "hi", Text: "hello",
		})
		db.Close()
	}
	// A registry file must be skipped, not reported.
	reg, err := openRegistry(filepath.Join(dir, "registry.db"))
	if err != nil {
		t.Fatal(err)
	}
	reg.Close()

	rows, err := supportStatus(dir)
	if err != nil {
		t.Fatal(err)
	}
	if len(rows) != 2 {
		t.Fatalf("walker found %d teams, want 2", len(rows))
	}
	for _, st := range rows {
		if st.Members != 1 || st.Conversations != 1 || st.Messages != 1 || st.LastMessageAt == 0 {
			t.Fatalf("structural counts wrong: %+v", st)
		}
	}
}
