package main

import (
	"bytes"
	"encoding/json"
	"os"
	"testing"
)

func TestSealOpenRoundTrip(t *testing.T) {
	pub, priv, err := newTeamKeypair()
	if err != nil {
		t.Fatal(err)
	}
	sealed, err := sealJSON(pub, map[string]string{"subject": "Portable hole complaint", "html": "<p>bouncy</p>"})
	if err != nil {
		t.Fatal(err)
	}
	pt, err := openSealed(priv, sealed)
	if err != nil {
		t.Fatal(err)
	}
	var got map[string]string
	if err := json.Unmarshal(pt, &got); err != nil {
		t.Fatal(err)
	}
	if got["subject"] != "Portable hole complaint" {
		t.Fatalf("round trip lost content: %v", got)
	}
}

func TestSealIsNonDeterministic(t *testing.T) {
	pub, _, err := newTeamKeypair()
	if err != nil {
		t.Fatal(err)
	}
	a, _ := sealBytes(pub, []byte("same plaintext"))
	b, _ := sealBytes(pub, []byte("same plaintext"))
	if a == b {
		t.Fatal("two seals of the same plaintext must differ (fresh ephemeral key + IV)")
	}
}

func TestOpenSealedRejectsWrongKey(t *testing.T) {
	pub, _, _ := newTeamKeypair()
	_, otherPriv, _ := newTeamKeypair()
	sealed, _ := sealBytes(pub, []byte("secret"))
	if _, err := openSealed(otherPriv, sealed); err == nil {
		t.Fatal("opening with the wrong team key must fail")
	}
}

// TestInteropVector pins the wire format against test/interop/seal-vector.json,
// the same fixture the Node test (test/crypto-interop.test.mjs) opens with
// crypto.js. If either side drifts from ephPub(65)||iv(12)||ct with
// HKDF-SHA256(info="jelly-seal"), one of the two suites fails.
func TestInteropVector(t *testing.T) {
	raw, err := os.ReadFile("test/interop/seal-vector.json")
	if err != nil {
		t.Skipf("interop vector not present: %v", err)
	}
	var v struct {
		PrivPKCS8 string `json:"privPkcs8"`
		Pub       string `json:"pub"`
		Sealed    string `json:"sealed"`
		Plaintext string `json:"plaintext"`
	}
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	priv, err := b64urlDecode(v.PrivPKCS8)
	if err != nil {
		t.Fatal(err)
	}
	pt, err := openSealed(priv, v.Sealed)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(pt, []byte(v.Plaintext)) {
		t.Fatalf("vector plaintext mismatch: got %q want %q", pt, v.Plaintext)
	}
	// And a fresh seal to the vector's public key must open with its private key.
	sealed, err := sealBytes(v.Pub, []byte("fresh"))
	if err != nil {
		t.Fatal(err)
	}
	pt2, err := openSealed(priv, sealed)
	if err != nil || string(pt2) != "fresh" {
		t.Fatalf("fresh seal to vector pub failed: %v %q", err, pt2)
	}
}
