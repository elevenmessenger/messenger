package main

import (
	"encoding/json"
	"net/http"
	"strings"
	"testing"
)

// A setup invite (grants_admin) makes its claimer an admin; ordinary invites
// leave the claimer a member. See docs/conversational-onboarding.md.
func TestSetupInviteGrantsAdminRole(t *testing.T) {
	ts, srv := newTestServer(t)

	// Minted the way add-instance does: admin-authed create with grants_admin.
	r := adminPost(t, ts.URL+"/api/admin/key-invites",
		`{"id":"setup-inv","claim_hash":"`+testClaimHash+`","grants_admin":true}`)
	if r.StatusCode != http.StatusOK {
		t.Fatalf("create setup invite: want 200, got %d", r.StatusCode)
	}
	var created struct {
		UserID string `json:"user_id"`
	}
	json.NewDecoder(r.Body).Decode(&created)

	// The join page learns it's a setup invite from the (public) inspect.
	var info struct {
		OK          bool `json:"ok"`
		GrantsAdmin bool `json:"grants_admin"`
	}
	resp, _ := http.Get(ts.URL + "/api/key-invite/setup-inv")
	json.NewDecoder(resp.Body).Decode(&info)
	if !info.OK || !info.GrantsAdmin {
		t.Fatalf("inspect: want ok+grants_admin, got %+v", info)
	}

	if _, ok, _ := srv.db.claimKeyInvite("setup-inv", "", "", testClaimSecret); !ok {
		t.Fatalf("claim failed")
	}
	if role := srv.db.userRole(created.UserID); role != "admin" {
		t.Fatalf("claimer role: want admin, got %q", role)
	}

	// An ordinary invite must not grant anything.
	adminPost(t, ts.URL+"/api/admin/key-invites", `{"id":"plain-inv","claim_hash":"`+testClaimHash+`"}`)
	resp, _ = http.Get(ts.URL + "/api/key-invite/plain-inv")
	info = struct {
		OK          bool `json:"ok"`
		GrantsAdmin bool `json:"grants_admin"`
	}{}
	json.NewDecoder(resp.Body).Decode(&info)
	if info.GrantsAdmin {
		t.Fatalf("plain invite must not grant admin")
	}
	uid, _ := srv.db.createUser("")
	srv.db.createKeyInvite("plain-inv2", uid, "", testClaimHash, 0)
	srv.db.claimKeyInvite("plain-inv2", "", "", testClaimSecret)
	if role := srv.db.userRole(uid); role != "member" {
		t.Fatalf("ordinary claimer role: want member, got %q", role)
	}
}

// Admin endpoints accept a member device token when the member's user holds the
// admin role — and still reject everyone else's.
func TestRoleBasedAdminAuth(t *testing.T) {
	ts, srv := newTestServer(t)

	adminUID, _ := srv.db.createUser("")
	srv.db.createKeyInvite("adm", adminUID, "", testClaimHash, 0)
	srv.db.setInviteGrantsAdmin("adm")
	adminTok, _, _ := srv.db.claimKeyInvite("adm", "", "", testClaimSecret)

	memberUID, _ := srv.db.createUser("")
	srv.db.createKeyInvite("mem", memberUID, "", testClaimHash, 0)
	memberTok, _, _ := srv.db.claimKeyInvite("mem", "", "", testClaimSecret)

	get := func(bearer string) int {
		req, _ := http.NewRequest("GET", ts.URL+"/api/admin/settings", nil)
		req.Header.Set("Authorization", "Bearer "+bearer)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("request: %v", err)
		}
		resp.Body.Close()
		return resp.StatusCode
	}
	if code := get(adminTok); code != http.StatusOK {
		t.Fatalf("admin-role device token: want 200, got %d", code)
	}
	if code := get(memberTok); code != http.StatusUnauthorized {
		t.Fatalf("member device token: want 401, got %d", code)
	}
	if code := get("admintok"); code != http.StatusOK {
		t.Fatalf("admin bearer token: want 200, got %d", code)
	}

	// A role-admin can write settings with their device token too — the setup
	// conversation's whole write path.
	req, _ := http.NewRequest("POST", ts.URL+"/api/admin/settings", strings.NewReader(`{"setup_complete":true}`))
	req.Header.Set("Authorization", "Bearer "+adminTok)
	req.Header.Set("Content-Type", "application/json")
	resp, _ := http.DefaultClient.Do(req)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("role-admin set settings: want 200, got %d", resp.StatusCode)
	}
	if !srv.db.setupComplete() {
		t.Fatalf("setup_complete not persisted")
	}
}

// /api/me tells a member their role and whether first-run setup is done — the
// client-side gate for the setup conversation.
func TestMeExposesRoleAndSetupState(t *testing.T) {
	ts, srv := newTestServer(t)
	uid, _ := srv.db.createUser("")
	srv.db.createKeyInvite("adm", uid, "", testClaimHash, 0)
	srv.db.setInviteGrantsAdmin("adm")
	tok, _, _ := srv.db.claimKeyInvite("adm", "", "", testClaimSecret)

	me := func() (role string, setup bool) {
		resp, _ := http.Get(ts.URL + "/api/me?token=" + tok)
		var body struct {
			Role          string `json:"role"`
			SetupComplete bool   `json:"setup_complete"`
		}
		json.NewDecoder(resp.Body).Decode(&body)
		return body.Role, body.SetupComplete
	}
	role, setup := me()
	if role != "admin" || setup {
		t.Fatalf("fresh admin: want admin/incomplete, got %q/%v", role, setup)
	}
	srv.db.setSetupComplete(true)
	if _, setup = me(); !setup {
		t.Fatalf("want setup_complete true after set")
	}
}
