package main

// 🤖 Cross-impl pin for the vault recovery wrap (#995). The recovery KEK format
// (PBKDF2-SHA256, salt(16)||iv(12)||ct) must be byte-identical to
// vaultcrypto.js, so a wrap minted in the browser opens in the CLI and vice
// versa — the escrowed break-glass has to work no matter where it was made.
// test/recovery-vector.json carries a JS-minted blob AND a Go-minted blob; both
// suites (this + test/vaultcrypto.test.mjs) unwrap BOTH to the same key.

import (
	"encoding/json"
	"os"
	"testing"
)

func loadRecoveryVector(t *testing.T) struct {
	Passphrase string `json:"passphrase"`
	PrivateKey string `json:"privateKey"`
	JsWrapped  string `json:"jsWrapped"`
	GoWrapped  string `json:"goWrapped"`
} {
	t.Helper()
	raw, err := os.ReadFile("../test/recovery-vector.json")
	if err != nil {
		t.Fatalf("read vector: %v", err)
	}
	var v struct {
		Passphrase string `json:"passphrase"`
		PrivateKey string `json:"privateKey"`
		JsWrapped  string `json:"jsWrapped"`
		GoWrapped  string `json:"goWrapped"`
	}
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatalf("parse vector: %v", err)
	}
	return v
}

// TestRecoveryVector proves Go opens the JS-minted blob (and, once filled, the
// Go-minted blob) — the JS→Go and Go→Go directions.
func TestRecoveryVector(t *testing.T) {
	v := loadRecoveryVector(t)
	got, err := unwrapVaultPrivRecovery(v.JsWrapped, v.Passphrase)
	if err != nil {
		t.Fatalf("Go could not open the JS-minted recovery wrap: %v", err)
	}
	if got != v.PrivateKey {
		t.Fatalf("JS→Go mismatch:\n got %s\nwant %s", got, v.PrivateKey)
	}
	if v.GoWrapped != "" && v.GoWrapped != "PLACEHOLDER_FILLED_BY_GO_TEST" {
		got, err := unwrapVaultPrivRecovery(v.GoWrapped, v.Passphrase)
		if err != nil || got != v.PrivateKey {
			t.Fatalf("Go could not open the committed Go-minted wrap: %v (got %s)", err, got)
		}
	}
	// Emit a fresh Go-minted blob for the vector's goWrapped field (fill it in
	// once; the JS suite must then open it too). `go test -run RecoveryVector -v`.
	mint, err := wrapVaultPrivRecovery(v.PrivateKey, v.Passphrase)
	if err != nil {
		t.Fatalf("Go mint: %v", err)
	}
	t.Logf("goWrapped=%s", mint)
}

// TestRecoveryRoundTrip: Go wrap → Go unwrap, and a wrong passphrase never
// yields a wrong-but-accepted key (it fails the GCM tag).
func TestRecoveryRoundTrip(t *testing.T) {
	v := loadRecoveryVector(t)
	wrapped, err := wrapVaultPrivRecovery(v.PrivateKey, "another-strong-passphrase-xyz")
	if err != nil {
		t.Fatal(err)
	}
	back, err := unwrapVaultPrivRecovery(wrapped, "another-strong-passphrase-xyz")
	if err != nil || back != v.PrivateKey {
		t.Fatalf("round-trip failed: %v (got %s)", err, back)
	}
	if _, err := unwrapVaultPrivRecovery(wrapped, "wrong-passphrase"); err == nil {
		t.Fatal("a wrong passphrase must never open the recovery wrap")
	}
}
