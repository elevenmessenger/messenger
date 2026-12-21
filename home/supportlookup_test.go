package main

import (
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"testing"
)

// homeBlob builds an EHB1 envelope with the given header keys and a junk body.
func homeBlob(keys map[string]string) []byte {
	h, _ := json.Marshal(map[string]any{"keys": keys})
	out := []byte("EHB1")
	out = binary.BigEndian.AppendUint32(out, uint32(len(h)))
	out = append(out, h...)
	return append(out, []byte("ciphertext")...)
}

func supportGet(t *testing.T, url, tok string) (int, supportSummary, string) {
	t.Helper()
	r := do(t, "GET", url, tok, nil, nil)
	defer r.Body.Close()
	raw, _ := io.ReadAll(r.Body)
	var out supportSummary
	json.Unmarshal(raw, &out)
	return r.StatusCode, out, string(raw)
}

func TestSupportLookupOffByDefault(t *testing.T) {
	ts, s := newTestServer(t)
	uid, _ := seedUser(t, s)
	if code, _, _ := supportGet(t, ts.URL+"/api/support/account/"+uid, "anything"); code != http.StatusNotFound {
		t.Fatalf("unconfigured lookup = %d, want 404", code)
	}
}

func TestSupportLookupCountsKindsOnly(t *testing.T) {
	ts, s := newTestServer(t)
	key := "operator-support-key"
	sum := sha256.Sum256([]byte(key))
	s.supportKeyHash = parseSupportKeyHash(hex.EncodeToString(sum[:]))
	uid, tok := seedUser(t, s)

	if code, _, _ := supportGet(t, ts.URL+"/api/support/account/"+uid, ""); code != http.StatusUnauthorized {
		t.Fatalf("no key = %d, want 401", code)
	}
	if code, _, _ := supportGet(t, ts.URL+"/api/support/account/"+uid, tok); code != http.StatusUnauthorized {
		t.Fatalf("a member's link token = %d, want 401", code)
	}

	// No blob yet: the account exists (a passkey, a signed-in browser) but
	// nothing unlocks is not claimed — there's no list to unlock.
	code, out, _ := supportGet(t, ts.URL+"/api/support/account/"+uid, key)
	if code != http.StatusOK || !out.Exists || out.Blob || out.SignedIn != 1 || out.Anchors["passkey"] != 1 {
		t.Fatalf("before a blob: %d %+v", code, out)
	}

	creds, _ := s.store.listCredentialMeta(uid)
	liveCred := creds[0].ID
	dev := "device/" + strings.Repeat("A", 22)
	secret := "WRAP-BYTES-MUST-NOT-LEAK"
	blob := homeBlob(map[string]string{dev: secret, liveCred: secret, "goneCred": secret})
	if _, conflict, err := s.store.putBlob(uid, blob, "0"); err != nil || conflict {
		t.Fatalf("putBlob: %v %v", err, conflict)
	}
	code, out, raw := supportGet(t, ts.URL+"/api/support/account/"+uid, key)
	if code != http.StatusOK {
		t.Fatalf("lookup = %d", code)
	}
	want := supportKeys{Readable: true, Devices: 1, Passkeys: 2, PasskeysLive: 1}
	if out.Keys != want || out.DevicesOnly || out.NothingUnlocks || out.BlobVersions != 1 {
		t.Fatalf("keys = %+v (devices_only=%v)", out, out.DevicesOnly)
	}
	for _, leak := range []string{secret, liveCred, dev, tok} {
		if strings.Contains(raw, leak) {
			t.Fatalf("the summary carries %q: %s", leak, raw)
		}
	}

	// Devices only: the lockout shape this lookup exists to spot.
	v, _ := s.store.listBlobVersions(uid)
	if _, conflict, err := s.store.putBlob(uid, homeBlob(map[string]string{dev: secret, "goneCred": secret}), v[0]); err != nil || conflict {
		t.Fatalf("putBlob: %v %v", err, conflict)
	}
	if _, out, _ = supportGet(t, ts.URL+"/api/support/account/"+uid, key); !out.DevicesOnly || out.NothingUnlocks {
		t.Fatalf("devices only not flagged: %+v", out)
	}

	// A phrase is a way in beyond devices.
	v, _ = s.store.listBlobVersions(uid)
	s.store.putBlob(uid, homeBlob(map[string]string{dev: secret, "phrase/v1": secret}), v[0])
	if _, out, _ = supportGet(t, ts.URL+"/api/support/account/"+uid, key); out.DevicesOnly || !out.Keys.Phrase {
		t.Fatalf("phrase not counted: %+v", out)
	}

	if code, _, _ := supportGet(t, ts.URL+"/api/support/account/x", key); code != http.StatusBadRequest {
		t.Fatalf("short code = %d, want 400", code)
	}
	if code, out, _ := supportGet(t, ts.URL+"/api/support/account/"+strings.Repeat("Z", 43), key); code != http.StatusOK || out.Exists {
		t.Fatalf("unknown account = %d %+v", code, out)
	}
}

func TestSupportAccountInAnchorsListing(t *testing.T) {
	ts, s := newTestServer(t)
	uid, tok := seedUser(t, s)
	r := do(t, "GET", ts.URL+"/api/anchors", tok, nil, nil)
	defer r.Body.Close()
	var out struct {
		Account string `json:"account"`
	}
	json.NewDecoder(r.Body).Decode(&out)
	if out.Account != uid {
		t.Fatalf("account = %q, want the member's own id", out.Account)
	}
}

func TestVaultKeyNamesRejectsJunk(t *testing.T) {
	for _, b := range [][]byte{nil, []byte("EHB1"), []byte("XXXX\x00\x00\x00\x02{}"), []byte("EHB1\xff\xff\xff\xff{}")} {
		if _, ok := vaultKeyNames(b); ok {
			t.Fatalf("accepted %q", b)
		}
	}
}
