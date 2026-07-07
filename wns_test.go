package main

import (
	"encoding/json"
	"net/http"
	"strings"
	"testing"
)

// Mirrors TestAPNsSubscribe: registration is token-gated, channel URIs are
// validated (WNS host only), stored hashed + upserted, and removable.
func TestWNSSubscribe(t *testing.T) {
	ts, s := newTestServer(t)

	adminPost(t, ts.URL+"/api/admin/key-invites", `{"label":"Win","id":"wns-invite","wrapped":"","claim_hash":"`+testClaimHash+`"}`)
	r, _ := http.Post(ts.URL+"/api/key-invite/wns-invite/claim", "application/json",
		strings.NewReader(`{"label":"Win","claim_secret":"`+testClaimSecret+`"}`))
	var claim struct {
		Ok    bool   `json:"ok"`
		Token string `json:"token"`
	}
	json.NewDecoder(r.Body).Decode(&claim)
	if !claim.Ok || claim.Token == "" {
		t.Fatalf("claim: %+v", claim)
	}
	post := func(path, body string) *http.Response {
		resp, err := http.Post(ts.URL+path, "application/json", strings.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		return resp
	}

	const uri = "https://db5.notify.windows.com/w/?token=abc123"

	// Bad session token refused.
	if resp := post("/api/wns/subscribe", `{"token":"nope","channel_uri":"`+uri+`"}`); resp.StatusCode != http.StatusForbidden {
		t.Fatalf("bad token: want 403, got %d", resp.StatusCode)
	}

	// A non-WNS channel URI is rejected (it would otherwise be an SSRF vector).
	if resp := post("/api/wns/subscribe", `{"token":"`+claim.Token+`","channel_uri":"https://evil.example.com/x"}`); resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("bad channel: want 400, got %d", resp.StatusCode)
	}

	// Valid registration lands; enabled=false without LCHAT_WNS_* configured.
	resp := post("/api/wns/subscribe", `{"token":"`+claim.Token+`","channel_uri":"`+uri+`"}`)
	var out struct {
		Ok      bool `json:"ok"`
		Enabled bool `json:"enabled"`
	}
	json.NewDecoder(resp.Body).Decode(&out)
	if !out.Ok || out.Enabled {
		t.Fatalf("subscribe: %+v", out)
	}
	rows, err := s.db.listWNSTokens()
	// The session token is stored hashed, never in clear (it's a live credential).
	if err != nil || len(rows) != 1 || rows[0].ChannelURI != uri || rows[0].TokenHash != hashToken(claim.Token) {
		t.Fatalf("stored: %v %v", rows, err)
	}

	// Re-registering the same channel updates in place, never duplicates.
	post("/api/wns/subscribe", `{"token":"`+claim.Token+`","channel_uri":"`+uri+`"}`)
	if rows, _ = s.db.listWNSTokens(); len(rows) != 1 {
		t.Fatalf("upsert: %v", rows)
	}

	if resp := post("/api/wns/unsubscribe", `{"token":"`+claim.Token+`","channel_uri":"`+uri+`"}`); resp.StatusCode != http.StatusOK {
		t.Fatalf("unsubscribe: %d", resp.StatusCode)
	}
	if rows, _ = s.db.listWNSTokens(); len(rows) != 0 {
		t.Fatalf("not removed: %v", rows)
	}
}

// Removing a user drops their WNS channels too (they hang off device-session tokens).
func TestRemoveUserDropsWNSTokens(t *testing.T) {
	db := newTestDB(t)
	if err := db.createKeyInvite("k1", "alice", "w", testClaimHash, 0); err != nil {
		t.Fatalf("createKeyInvite: %v", err)
	}
	tok, ok, err := db.claimKeyInvite("k1", "phone", "", testClaimSecret)
	if err != nil || !ok {
		t.Fatalf("claimKeyInvite: ok=%v err=%v", ok, err)
	}
	if err := db.addWNSToken(WNSToken{ChannelURI: "https://db5.notify.windows.com/w/?token=z", Token: tok}); err != nil {
		t.Fatalf("addWNSToken: %v", err)
	}
	if toks, _ := db.listWNSTokens(); len(toks) != 1 {
		t.Fatalf("precondition: want 1 wns token, got %d", len(toks))
	}
	if err := db.removeUser("alice"); err != nil {
		t.Fatalf("removeUser: %v", err)
	}
	if toks, _ := db.listWNSTokens(); len(toks) != 0 {
		t.Fatalf("removeUser left %d wns token(s)", len(toks))
	}
}
