package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"
)

// importPost issues a POST /api/import/messages as the given member token, with
// (or without) the admin bearer.
func importPost(t *testing.T, url, memberToken, body string, admin bool) *http.Response {
	t.Helper()
	req, _ := http.NewRequest("POST", url+"/api/import/messages?token="+memberToken, strings.NewReader(body))
	if admin {
		req.Header.Set("Authorization", "Bearer admintok")
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("request: %v", err)
	}
	return resp
}

// The backfill endpoint stores a caller-supplied created_at, authored by the
// member token — the imported-history path (eleven import slack).
func TestImportMessageBackdated(t *testing.T) {
	ts, srv := newTestServer(t)
	tok, _, tid := joinedMember(t, srv, "Ghost")

	past := time.Now().Unix() - 90*24*3600 // "three months of Slack history ago"
	body := fmt.Sprintf(`{"thread_id":%q,"blob":"ciphertext","created_at":%d}`, tid, past)
	r := importPost(t, ts.URL, tok, body, true)
	if r.StatusCode != http.StatusOK {
		t.Fatalf("import: want 200, got %d", r.StatusCode)
	}
	var m Message
	if err := json.NewDecoder(r.Body).Decode(&m); err != nil || m.ID == 0 {
		t.Fatalf("import response: %+v err=%v", m, err)
	}
	if m.CreatedAt != past {
		t.Fatalf("created_at: want %d, got %d", past, m.CreatedAt)
	}

	// The stored row carries the backdated created_at (native rendering and
	// thread ordering read this), and the author is genuinely the member.
	gr, _ := http.Get(ts.URL + "/api/messages?token=" + tok + "&thread=" + tid)
	var out struct{ Messages []Message }
	if err := json.NewDecoder(gr.Body).Decode(&out); err != nil || len(out.Messages) != 1 {
		t.Fatalf("fetch after import: %+v err=%v", out, err)
	}
	if out.Messages[0].CreatedAt != past || out.Messages[0].Blob != "ciphertext" {
		t.Fatalf("stored message: %+v", out.Messages[0])
	}
}

// Backfill is doubly gated: admin bearer AND a member token for the author.
func TestImportMessageGating(t *testing.T) {
	ts, srv := newTestServer(t)
	tok, _, tid := joinedMember(t, srv, "Ghost")
	past := time.Now().Unix() - 3600
	good := fmt.Sprintf(`{"thread_id":%q,"blob":"x","created_at":%d}`, tid, past)

	if r := importPost(t, ts.URL, tok, good, false); r.StatusCode != http.StatusUnauthorized {
		t.Fatalf("no admin: want 401, got %d", r.StatusCode)
	}
	if r := importPost(t, ts.URL, "bogus", good, true); r.StatusCode != http.StatusForbidden {
		t.Fatalf("bad member token: want 403, got %d", r.StatusCode)
	}
	// A valid member can't backfill into a thread they're not in.
	otherTok, _, _ := joinedMember(t, srv, "Other")
	if r := importPost(t, ts.URL, otherTok, good, true); r.StatusCode != http.StatusForbidden {
		t.Fatalf("foreign thread: want 403, got %d", r.StatusCode)
	}
}

// created_at must be a past timestamp — the endpoint backfills history, never
// plants future messages.
func TestImportMessageRejectsBadTimestamps(t *testing.T) {
	ts, srv := newTestServer(t)
	tok, _, tid := joinedMember(t, srv, "Ghost")

	for name, createdAt := range map[string]int64{
		"zero":   0,
		"future": time.Now().Unix() + 3600,
	} {
		body := fmt.Sprintf(`{"thread_id":%q,"blob":"x","created_at":%d}`, tid, createdAt)
		if r := importPost(t, ts.URL, tok, body, true); r.StatusCode != http.StatusBadRequest {
			t.Fatalf("%s created_at: want 400, got %d", name, r.StatusCode)
		}
	}
	// Missing blob is rejected like postMessage.
	body := fmt.Sprintf(`{"thread_id":%q,"created_at":%d}`, tid, time.Now().Unix()-1)
	if r := importPost(t, ts.URL, tok, body, true); r.StatusCode != http.StatusBadRequest {
		t.Fatalf("missing blob: want 400, got %d", r.StatusCode)
	}
}

// Device invites accept an optional expires_in; expired ones can't be claimed.
func TestDeviceInviteExpiry(t *testing.T) {
	ts, srv := newTestServer(t)
	tok, _, _ := joinedMember(t, srv, "Member")

	mint := func(id string, expiresIn int64) *http.Response {
		body := fmt.Sprintf(`{"token":%q,"id":%q,"wrapped":"w","claim_hash":%q,"expires_in":%d}`,
			tok, id, testClaimHash, expiresIn)
		r, err := http.Post(ts.URL+"/api/device-invites", "application/json", strings.NewReader(body))
		if err != nil {
			t.Fatalf("mint: %v", err)
		}
		return r
	}

	if r := mint("dev-neg", -5); r.StatusCode != http.StatusBadRequest {
		t.Fatalf("negative expires_in: want 400, got %d", r.StatusCode)
	}

	// expires_in=0 (and absent) keeps the historical never-expires behavior.
	if r := mint("dev-forever", 0); r.StatusCode != http.StatusOK {
		t.Fatalf("mint forever: want 200, got %d", r.StatusCode)
	}
	ki, found, err := srv.db.getKeyInvite("dev-forever")
	if err != nil || !found || ki.Expired {
		t.Fatalf("forever invite: found=%v expired=%v err=%v", found, ki.Expired, err)
	}

	// A future expiry is stored and the invite stays claimable for now.
	if r := mint("dev-later", 3600); r.StatusCode != http.StatusOK {
		t.Fatalf("mint with expiry: want 200, got %d", r.StatusCode)
	}
	if _, ok, err := srv.db.claimKeyInvite("dev-later", "phone", "", testClaimSecret); err != nil || !ok {
		t.Fatalf("claim before expiry: ok=%v err=%v", ok, err)
	}

	// Once expires_at passes, the claim is refused. Seed the past expiry at the
	// DB layer (the handler only mints future ones) — the claim path is shared.
	uid, _ := srv.db.deviceTokenUser(tok)
	if err := srv.db.createKeyInvite("dev-expired", uid, "w", testClaimHash, time.Now().Unix()-10); err != nil {
		t.Fatalf("seed expired invite: %v", err)
	}
	if _, ok, err := srv.db.claimKeyInvite("dev-expired", "phone", "", testClaimSecret); err != nil || ok {
		t.Fatalf("claim after expiry: want refused, got ok=%v err=%v", ok, err)
	}
}
