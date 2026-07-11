package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
)

func sealTestBranding(t *testing.T, ts string) {
	t.Helper()
	body, _ := json.Marshal(map[string]string{
		"branding_blob":       "SEALED(branding)",
		"branding_salt":       "salt123",
		"branding_key_sealed": "WRAPPED(B)",
		"avatar_sealed":       "SEALED(avatar-bytes)",
	})
	r := adminReq(t, "POST", ts+"/api/admin/branding/seal", "application/json", body)
	if r.StatusCode != http.StatusOK {
		t.Fatalf("seal: %d", r.StatusCode)
	}
}

// Sealing stores only ciphertext and clears every plaintext counterpart; the
// public read serves the blob (openable only by link-holders), the member read
// adds the instance-key-sealed copy of B, and keyless surfaces fall back to
// the compiled-in default name.
func TestBrandingSeal(t *testing.T) {
	ts, srv := newTestServer(t)

	// Start named + branded in plaintext, as a real instance would.
	srv.db.setGroupName("Family Chat")
	srv.db.setGroupDescription("Our cosy corner")
	srv.db.setAdminName("Paul")
	srv.db.setAdminEmail("paul@example.com")
	srv.db.setConfig("server_avatar_alt", "A sunflower")

	sealTestBranding(t, ts.URL)

	// No plaintext branding remains anywhere in config.
	rows, err := srv.db.sql.Query("SELECT key, value FROM config")
	if err != nil {
		t.Fatalf("config: %v", err)
	}
	defer rows.Close()
	for rows.Next() {
		var k, v string
		rows.Scan(&k, &v)
		for _, secret := range []string{"Family Chat", "cosy", "Paul", "paul@example.com", "sunflower"} {
			if strings.Contains(v, secret) {
				t.Fatalf("plaintext %q survives sealing in config[%s]", secret, k)
			}
		}
	}

	// Public read: sealed marker + ciphertext, name fell back to the default,
	// name_set stays true (the space IS named — just not readably).
	r, _ := http.Get(ts.URL + "/api/group")
	var pub map[string]any
	json.NewDecoder(r.Body).Decode(&pub)
	if pub["sealed"] != true || pub["branding_blob"] != "SEALED(branding)" || pub["branding_salt"] != "salt123" {
		t.Fatalf("public group read = %v", pub)
	}
	if pub["name"] == "Family Chat" || pub["name_set"] != true {
		t.Fatalf("sealed name leak / name_set: %v", pub)
	}
	if _, leak := pub["branding_key_sealed"]; leak {
		t.Fatal("instance-key-sealed B served on the public read")
	}

	// Member read: adds the sealed B for bootstrap.
	tok := mintDeviceToken(t, srv.db, "m")
	r, _ = http.Get(ts.URL + "/api/group?token=" + tok)
	var mem map[string]any
	json.NewDecoder(r.Body).Decode(&mem)
	if mem["branding_key_sealed"] != "WRAPPED(B)" {
		t.Fatalf("member group read = %v", mem)
	}

	// The avatar serves the sealed bytes under the sealed content type.
	r, _ = http.Get(ts.URL + "/api/server-avatar")
	if ct := r.Header.Get("Content-Type"); ct != sealedAvatarMime {
		t.Fatalf("avatar content-type = %q", ct)
	}
}

// While sealed, the plaintext setters refuse — a stale admin surface must not
// write readable branding back beside the blob.
func TestBrandingSealGuardsPlaintextSetters(t *testing.T) {
	ts, srv := newTestServer(t)
	srv.db.setGroupName("Before")
	sealTestBranding(t, ts.URL)

	name, _ := json.Marshal(map[string]string{"name": "Plain Again"})
	if r := adminReq(t, "POST", ts.URL+"/api/admin/group", "application/json", name); r.StatusCode != http.StatusConflict {
		t.Fatalf("setGroup while sealed: want 409, got %d", r.StatusCode)
	}
	desc, _ := json.Marshal(map[string]string{"description": "readable"})
	if r := adminReq(t, "POST", ts.URL+"/api/group-description", "application/json", desc); r.StatusCode != http.StatusConflict {
		t.Fatalf("description while sealed: want 409, got %d", r.StatusCode)
	}
	if r := adminReq(t, "POST", ts.URL+"/api/admin/server-avatar", "image/png", []byte("png-bytes")); r.StatusCode != http.StatusConflict {
		t.Fatalf("avatar while sealed: want 409, got %d", r.StatusCode)
	}
}

// Invite reads carry the blob + salt so the join card (whose link fragment
// carries B) renders full branding before any key exists.
func TestBrandingOnKeyInvite(t *testing.T) {
	ts, srv := newTestServer(t)
	sealTestBranding(t, ts.URL)

	uid, _ := srv.db.createUser("")
	if err := srv.db.createKeyInvite("inv-brand", uid, "", testClaimHash, 0); err != nil {
		t.Fatalf("createKeyInvite: %v", err)
	}
	r, _ := http.Get(ts.URL + "/api/key-invite/inv-brand")
	var resp map[string]any
	json.NewDecoder(r.Body).Decode(&resp)
	if resp["ok"] != true || resp["branding_blob"] != "SEALED(branding)" || resp["branding_salt"] != "salt123" {
		t.Fatalf("key-invite read = %v", resp)
	}
}

// Unseal restores plaintext mode from client-supplied values (the server
// cannot decrypt) and clears the sealed rows + the now-useless sealed avatar.
func TestBrandingUnseal(t *testing.T) {
	ts, srv := newTestServer(t)
	sealTestBranding(t, ts.URL)

	body, _ := json.Marshal(map[string]string{
		"name": "Family Chat", "description": "Back in the clear",
		"admin_name": "Paul", "admin_email": "paul@example.com", "avatar_alt": "",
	})
	if r := adminReq(t, "POST", ts.URL+"/api/admin/branding/unseal", "application/json", body); r.StatusCode != http.StatusOK {
		t.Fatalf("unseal: %d", r.StatusCode)
	}
	if srv.db.brandingSealed() {
		t.Fatal("still sealed after unseal")
	}
	if got := srv.db.getGroupName(); got != "Family Chat" {
		t.Fatalf("name after unseal = %q", got)
	}
	if _, _, _, ok := srv.db.getInstanceAvatar(); ok {
		t.Fatal("sealed avatar bytes survived unseal")
	}
	// Unsealing twice conflicts (nothing to unseal).
	if r := adminReq(t, "POST", ts.URL+"/api/admin/branding/unseal", "application/json", body); r.StatusCode != http.StatusConflict {
		t.Fatalf("double unseal: want 409, got %d", r.StatusCode)
	}
}

// Sealing is admin-only.
func TestBrandingSealRequiresAdmin(t *testing.T) {
	ts, _ := newTestServer(t)
	body, _ := json.Marshal(map[string]string{
		"branding_blob": "x", "branding_salt": "y", "branding_key_sealed": "z",
	})
	req, _ := http.NewRequest("POST", ts.URL+"/api/admin/branding/seal", bytes.NewReader(body))
	req.Header.Set("Authorization", "Bearer wrong")
	r, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("do: %v", err)
	}
	if r.StatusCode == http.StatusOK {
		t.Fatal("non-admin sealed branding")
	}
}
