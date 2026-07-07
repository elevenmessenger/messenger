package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"testing"

	"lchat/internal/bot"
	"lchat/internal/e2ee"
)

// enableMemberBots flips the admin toggle for a test server.
func enableMemberBots(t *testing.T, tsURL string) {
	t.Helper()
	resp := adminPost(t, tsURL+"/api/admin/settings", `{"member_bots":true}`)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("enable member bots: %d", resp.StatusCode)
	}
}

// vetAgent marks a provisioned agent available-to-members (the Helpers
// catalog bit — what makes it a legal POST /api/agents caller).
func vetAgent(t *testing.T, s *Server, token string) {
	t.Helper()
	uid, _ := s.db.deviceTokenUser(token)
	if err := s.db.setBotConfig(uid, "", "", "", "", "", true); err != nil {
		t.Fatal(err)
	}
}

func mintAgent(t *testing.T, tsURL, callerToken, label, ownerID string) (*http.Response, map[string]any) {
	t.Helper()
	kp, err := e2ee.GenerateUserKeypair()
	if err != nil {
		t.Fatal(err)
	}
	body, _ := json.Marshal(map[string]any{
		"token": callerToken, "label": label, "owner_user_id": ownerID, "public_key": kp.PublicKey,
	})
	resp, err := http.Post(tsURL+"/api/agents", "application/json", bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var out map[string]any
	json.NewDecoder(resp.Body).Decode(&out)
	return resp, out
}

// TestAgentsEndpointPolicy pins the minting rules: the admin toggle, the
// vetted-agent gate, quotas, name collisions, and owner sanity.
func TestAgentsEndpointPolicy(t *testing.T) {
	ts, s := newTestServer(t)
	owner := provisionNamed(t, ts.URL, "Owner", false)
	eleven := provisionNamed(t, ts.URL, "Eleven", true)
	ownerID, _ := s.db.deviceTokenUser(owner.Token)
	elevenID, _ := s.db.deviceTokenUser(eleven.Token)

	// Toggle off (the default): even a vetted agent is refused.
	vetAgent(t, s, eleven.Token)
	if resp, _ := mintAgent(t, ts.URL, eleven.Token, "Dawn", ownerID); resp.StatusCode != http.StatusForbidden {
		t.Fatalf("toggle off: want 403, got %d", resp.StatusCode)
	}
	enableMemberBots(t, ts.URL)

	// A person's token can't mint, and an unvetted agent can't either.
	if resp, _ := mintAgent(t, ts.URL, owner.Token, "Dawn", ownerID); resp.StatusCode != http.StatusForbidden {
		t.Fatalf("person mint: want 403, got %d", resp.StatusCode)
	}
	unvetted := provisionNamed(t, ts.URL, "Rogue", true)
	if resp, _ := mintAgent(t, ts.URL, unvetted.Token, "Dawn", ownerID); resp.StatusCode != http.StatusForbidden {
		t.Fatalf("unvetted mint: want 403, got %d", resp.StatusCode)
	}

	// Reserved and colliding names bounce; a bot can't own bots.
	if resp, _ := mintAgent(t, ts.URL, eleven.Token, "Eleven", ownerID); resp.StatusCode != http.StatusConflict {
		t.Fatalf("reserved name: want 409, got %d", resp.StatusCode)
	}
	if resp, _ := mintAgent(t, ts.URL, eleven.Token, "Dawn", elevenID); resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("bot owner: want 400, got %d", resp.StatusCode)
	}

	// Quota: three bots per owner, the fourth bounces, and a taken label 409s.
	var firstBot string
	for i := 0; i < 3; i++ {
		resp, out := mintAgent(t, ts.URL, eleven.Token, fmt.Sprintf("Bot%d", i), ownerID)
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("mint %d: %d", i, resp.StatusCode)
		}
		if i == 0 {
			firstBot, _ = out["user_id"].(string)
			tok, _ := out["device_token"].(string)
			if !s.tokenOK(tok) {
				t.Fatal("minted device token doesn't authenticate")
			}
		}
	}
	if resp, _ := mintAgent(t, ts.URL, eleven.Token, "Bot3", ownerID); resp.StatusCode != http.StatusTooManyRequests {
		t.Fatalf("quota: want 429, got %d", resp.StatusCode)
	}
	if resp, _ := mintAgent(t, ts.URL, eleven.Token, "Bot0", ownerID); resp.StatusCode != http.StatusConflict {
		t.Fatalf("taken label: want 409, got %d", resp.StatusCode)
	}

	// Delete: a stranger can't, the owner can, and the quota frees up.
	stranger := provisionNamed(t, ts.URL, "Stranger", false)
	req, _ := http.NewRequest(http.MethodDelete, ts.URL+"/api/agents/"+firstBot+"?token="+stranger.Token, nil)
	resp, _ := http.DefaultClient.Do(req)
	resp.Body.Close()
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("stranger delete: want 403, got %d", resp.StatusCode)
	}
	req, _ = http.NewRequest(http.MethodDelete, ts.URL+"/api/agents/"+firstBot+"?token="+owner.Token, nil)
	resp, _ = http.DefaultClient.Do(req)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("owner delete: %d", resp.StatusCode)
	}
	if s.db.memberBotCount(ownerID) != 2 {
		t.Fatalf("quota after delete: %d", s.db.memberBotCount(ownerID))
	}
	// Deleting a person (or the trio) through this endpoint is impossible.
	req, _ = http.NewRequest(http.MethodDelete, ts.URL+"/api/agents/"+elevenID+"?token="+owner.Token, nil)
	resp, _ = http.DefaultClient.Do(req)
	resp.Body.Close()
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("delete trio bot: want 404, got %d", resp.StatusCode)
	}
}

// TestSelfProvision drives the sidecar-side mint: keypair generated locally,
// session complete, and the identity visible as an agent owned by the member.
func TestSelfProvision(t *testing.T) {
	ts, s := newTestServer(t)
	owner := provisionNamed(t, ts.URL, "Owner", false)
	eleven := provisionNamed(t, ts.URL, "Eleven", true)
	vetAgent(t, s, eleven.Token)
	enableMemberBots(t, ts.URL)
	ownerID, _ := s.db.deviceTokenUser(owner.Token)

	sess, err := bot.SelfProvision(ts.URL, eleven.Token, "Dawn", ownerID)
	if err != nil {
		t.Fatalf("SelfProvision: %v", err)
	}
	if sess.Token == "" || sess.UserPriv == "" || sess.Owner != ownerID {
		t.Fatalf("bad session: %+v", sess)
	}
	uid, _ := s.db.deviceTokenUser(sess.Token)
	var isAgent int
	var createdFor string
	s.db.sql.QueryRow("SELECT COALESCE(is_agent,0), COALESCE(created_for,'') FROM users WHERE id = ?", uid).
		Scan(&isAgent, &createdFor)
	if isAgent != 1 || createdFor != ownerID {
		t.Fatalf("minted user: agent=%d owner=%q", isAgent, createdFor)
	}
	// NOT vetted: a member bot must not appear in the Helpers catalog nor get
	// the full-roster read.
	if s.db.isVettedAgent(uid) {
		t.Fatal("member bot must not be vetted")
	}
}
