package main

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"testing"
	"time"

	"lchat/internal/client"
	"lchat/internal/e2ee"
)

// fakeHome serves a sealed vault blob the way home's GET /api/blob does —
// bearer-gated, opaque bytes.
func fakeHome(t *testing.T, token string, envelope []byte) *httptest.Server {
	t.Helper()
	mux := http.NewServeMux()
	mux.HandleFunc("GET /api/blob", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+token {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		w.Header().Set("Content-Type", "application/octet-stream")
		w.Write(envelope)
	})
	ts := httptest.NewServer(mux)
	t.Cleanup(ts.Close)
	return ts
}

func sealVault(t *testing.T, v *client.Vault) (envelope []byte, dekB64 string) {
	t.Helper()
	dek, err := e2ee.GenerateKey()
	if err != nil {
		t.Fatal(err)
	}
	envelope, err = client.SealHomeBlob(v, dek, map[string]string{"cred-1": "opaque"})
	if err != nil {
		t.Fatal(err)
	}
	return envelope, e2ee.B64uEncode(dek)
}

// The silent re-sync path: a saved home session pulls the vault and fills the
// store — no ceremony, no browser.
func TestSigninResyncFillsStore(t *testing.T) {
	vault := &client.Vault{V: 1, Servers: []client.VaultServer{
		{URL: "https://alpha.11ch.at", Name: "Alpha", Starred: true,
			Credentials: &client.VaultCredentials{Token: "tokA", UserPub: "pubA", UserPriv: "privA", Name: "Paul"}},
		{URL: "https://gone.11ch.at", Name: "Old", Archived: true,
			Credentials: &client.VaultCredentials{Token: "tokB", UserPub: "pubB", UserPriv: "privB"}},
		{URL: "https://bare.11ch.at", Name: "Bookmark"},
	}}
	envelope, dekB64 := sealVault(t, vault)
	home := fakeHome(t, "hometok", envelope)

	dir := t.TempDir()
	st, err := openStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	if err := st.saveHomeSession(&client.HomeSession{V: 1, Base: home.URL, Token: "hometok", CredID: "cred-1", DEK: dekB64}); err != nil {
		t.Fatal(err)
	}

	runSignin(st, nil) // dies (exits) on failure; success writes spaces

	sessions, err := st.spaces()
	if err != nil {
		t.Fatal(err)
	}
	if len(sessions) != 1 {
		t.Fatalf("want 1 restorable space, got %d", len(sessions))
	}
	s := sessions[0]
	if s.Base != "https://alpha.11ch.at" || s.Token != "tokA" || s.Name != "Paul" ||
		s.SpaceName != "Alpha" || !s.Starred || !s.LabelPublished {
		t.Fatalf("restored session: %+v", s)
	}
	if _, err := os.Stat(filepath.Join(dir, "spaces", "alpha.11ch.at.json")); err != nil {
		t.Fatalf("session file: %v", err)
	}
}

// The loopback listener: the browser's redirect lands the ?d= payload with the
// terminal, the success page renders, and duplicate hits don't wedge it.
func TestLoopbackCallback(t *testing.T) {
	lb, err := startLoopback()
	if err != nil {
		t.Fatal(err)
	}
	defer lb.close()

	base := "http://127.0.0.1:" + strconv.Itoa(lb.port)
	if resp, err := http.Get(base + "/cb"); err != nil || resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("missing d: %v %v", err, resp.Status)
	}
	for i := 0; i < 2; i++ { // a reload of the success page must not block
		resp, err := http.Get(base + "/cb?d=sealed-code")
		if err != nil || resp.StatusCode != http.StatusOK {
			t.Fatalf("callback hit %d: %v", i, err)
		}
		resp.Body.Close()
	}
	select {
	case d := <-lb.got:
		if d != "sealed-code" {
			t.Fatalf("got %q", d)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("payload never delivered")
	}
}

// Legacy migration: a single-space ~/.eleven/session.json from the pre-signin
// CLI moves into spaces/ on first store open.
func TestLegacySessionMigration(t *testing.T) {
	dir := t.TempDir()
	legacy := &client.Session{Base: "https://old.11ch.at", Token: "tok", Name: "Paul", UserPub: "p", UserPriv: "k"}
	if err := legacy.Save(filepath.Join(dir, "session.json")); err != nil {
		t.Fatal(err)
	}
	st, err := openStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	sessions, err := st.spaces()
	if err != nil {
		t.Fatal(err)
	}
	if len(sessions) != 1 || sessions[0].Base != "https://old.11ch.at" {
		t.Fatalf("migrated: %+v", sessions)
	}
	if _, err := os.Stat(filepath.Join(dir, "session.json")); !os.IsNotExist(err) {
		t.Fatal("legacy file still present")
	}
}
