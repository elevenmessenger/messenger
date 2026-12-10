package messenger

import (
	"bytes"
	"encoding/json"
	"net/http"
	"testing"

	"lchat/internal/e2ee"
)

// pqMember makes a keyed member and returns (user id, device token).
func pqMember(t *testing.T, srv *Server, label string, withPubkey bool) (string, string) {
	t.Helper()
	uid, err := srv.db.createUser(label)
	if err != nil {
		t.Fatal(err)
	}
	if withPubkey {
		kp, _ := e2ee.GenerateUserKeypair()
		if err := srv.db.setUserPublicKey(uid, kp.PublicKey, ""); err != nil {
			t.Fatal(err)
		}
	}
	tok, err := srv.db.createDeviceToken(uid, "test")
	if err != nil {
		t.Fatal(err)
	}
	return uid, tok
}

func postPQKey(t *testing.T, base, token, key string) int {
	t.Helper()
	b, _ := json.Marshal(map[string]string{"token": token, "pq_public_key": key})
	resp, err := http.Post(base+"/api/pqkey", "application/json", bytes.NewReader(b))
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	return resp.StatusCode
}

func getPQKeys(t *testing.T, base, token string) (int, map[string]string) {
	t.Helper()
	resp, err := http.Get(base + "/api/pqkeys?token=" + token)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var out struct {
		Keys map[string]string `json:"keys"`
	}
	json.NewDecoder(resp.Body).Decode(&out)
	return resp.StatusCode, out.Keys
}

func journalKinds(t *testing.T, srv *Server, kind string) int {
	t.Helper()
	var n int
	if err := srv.db.sql.QueryRow("SELECT COUNT(*) FROM event_journal WHERE kind = ?", kind).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func TestPQKeyPublishIsOnceJournalledAndServed(t *testing.T) {
	ts, srv := newTestServer(t)
	alice, aliceTok := pqMember(t, srv, "Alice", true)
	_, bobTok := pqMember(t, srv, "Bob", true)
	k1, _ := e2ee.GeneratePQKeypair()
	k2, _ := e2ee.GeneratePQKeypair()

	if code := postPQKey(t, ts.URL, aliceTok, k1.PublicKey); code != http.StatusOK {
		t.Fatalf("first publish: %d", code)
	}
	// Same key again (a second device re-publishing): fine, no second event.
	if code := postPQKey(t, ts.URL, aliceTok, k1.PublicKey); code != http.StatusOK {
		t.Fatalf("re-publish same key: %d", code)
	}
	// A different key (two devices raced to mint one): refused.
	if code := postPQKey(t, ts.URL, aliceTok, k2.PublicKey); code != http.StatusConflict {
		t.Fatalf("different key: got %d, want 409", code)
	}
	if n := journalKinds(t, srv, "pqkey"); n != 1 {
		t.Fatalf("pqkey journal events = %d, want 1", n)
	}

	// Bob shares no thread with Alice yet, so — like the roster — he can't see
	// her key (or learn her user id from it).
	if code, keys := getPQKeys(t, ts.URL, bobTok); code != http.StatusOK || len(keys) != 0 {
		t.Fatalf("unconnected GET /api/pqkeys: %d %v", code, keys)
	}
	// Alice always sees her own.
	if _, keys := getPQKeys(t, ts.URL, aliceTok); keys[alice] != k1.PublicKey {
		t.Fatalf("own key not served: %v", keys)
	}
	// Once they share a thread, Bob sees it.
	bob, _ := srv.db.deviceTokenUser(bobTok)
	if _, err := srv.db.createThread("group", "n", []ThreadMemberKey{{UserID: alice, Wrapped: "w"}, {UserID: bob, Wrapped: "w"}}); err != nil {
		t.Fatal(err)
	}
	code, keys := getPQKeys(t, ts.URL, bobTok)
	if code != http.StatusOK || keys[alice] != k1.PublicKey || len(keys) != 1 {
		t.Fatalf("connected GET /api/pqkeys: %d %v", code, keys)
	}
}

func TestPQKeyRefusals(t *testing.T) {
	ts, srv := newTestServer(t)
	_, keyless := pqMember(t, srv, "NoPubkey", false)
	_, tok := pqMember(t, srv, "Carol", true)
	good, _ := e2ee.GeneratePQKeypair()

	if code := postPQKey(t, ts.URL, keyless, good.PublicKey); code != http.StatusConflict {
		t.Errorf("member without a P-256 key: got %d, want 409", code)
	}
	if code := postPQKey(t, ts.URL, "not-a-token", good.PublicKey); code != http.StatusForbidden {
		t.Errorf("bad token: got %d, want 403", code)
	}
	user, _ := e2ee.GenerateUserKeypair() // a P-256 key is not an ML-KEM key
	for _, bad := range []string{"", "!!!", user.PublicKey, good.PublicKey[:100]} {
		if code := postPQKey(t, ts.URL, tok, bad); code != http.StatusBadRequest {
			t.Errorf("malformed key %.12q: got %d, want 400", bad, code)
		}
	}
	if code, _ := getPQKeys(t, ts.URL, "not-a-token"); code != http.StatusForbidden {
		t.Errorf("GET with bad token: got %d, want 403", code)
	}
}

// Removing a member drops their key with them (ON DELETE CASCADE), so a
// writer never wraps to a departed member's ML-KEM key.
func TestPQKeyGoesWithTheMember(t *testing.T) {
	ts, srv := newTestServer(t)
	gone, goneTok := pqMember(t, srv, "Leaver", true)
	_, stayTok := pqMember(t, srv, "Stayer", true)
	k, _ := e2ee.GeneratePQKeypair()
	if code := postPQKey(t, ts.URL, goneTok, k.PublicKey); code != http.StatusOK {
		t.Fatalf("publish: %d", code)
	}
	if _, err := srv.db.sql.Exec("DELETE FROM users WHERE id = ?", gone); err != nil {
		t.Fatal(err)
	}
	if _, keys := getPQKeys(t, ts.URL, goneTok); len(keys) != 0 {
		t.Fatalf("departed member's key still served: %v", keys)
	}
	if _, keys := getPQKeys(t, ts.URL, stayTok); len(keys) != 0 {
		t.Fatalf("departed member's key still served: %v", keys)
	}
}
