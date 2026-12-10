package cloud

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/hkdf"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"strings"
	"testing"
)

// 🤖 The platform's own golden vectors (carlosframework/platform
// internal/appconfig/crypto_test.go TestSealOpenGoldenVector and
// crypto_bind_test.go TestBoundEnvelopeGoldenVector): the same fixed
// recipient key, ephemeral key, nonce and plaintext must give the same
// envelope byte for byte, or a fleet box can't open what cloud seals.

func fixedTestScalar(b byte) []byte {
	s := make([]byte, 32)
	for i := range s {
		s[i] = b
	}
	s[0] = 0x01
	return s
}

func sealVectorKeys(t *testing.T) (recipient, eph *ecdh.PrivateKey, nonce []byte) {
	t.Helper()
	var err error
	if recipient, err = ecdh.P256().NewPrivateKey(fixedTestScalar(0x11)); err != nil {
		t.Fatal(err)
	}
	if eph, err = ecdh.P256().NewPrivateKey(fixedTestScalar(0x22)); err != nil {
		t.Fatal(err)
	}
	nonce = make([]byte, 12)
	for i := range nonce {
		nonce[i] = byte(i + 1)
	}
	return recipient, eph, nonce
}

func TestCarlokuSealV1GoldenVector(t *testing.T) {
	recipient, eph, nonce := sealVectorKeys(t)
	const want = "BKtNPVwwBQiJVQNbG6mW7bJMPFZfpNRwU1bRNeKQcV29Pzvpof1ONhvRxqXEJnk/4+qdPPRg1qWtCl0sgEsTaUgBAgMEBQYHCAkKCwwPFyVKJUipEHkmgC9Wpeogyu3CLH/32CzrKb0y"
	got, err := carlokuSealWith(eph, nonce, recipient.PublicKey(), "", carlokuSealInfoV1, nil, []byte("s3kr1t-value"))
	if err != nil || got != want {
		t.Fatalf("v1 envelope drifted from the platform's:\n got:  %s\n want: %s (%v)", got, want, err)
	}
}

func TestCarlokuSealV2GoldenVector(t *testing.T) {
	recipient, eph, nonce := sealVectorKeys(t)
	aad, err := carlokuBindingAAD("bab", "keymail")
	if err != nil {
		t.Fatal(err)
	}
	const want = "Q1NCMgSrTT1cMAUIiVUDWxuplu2yTDxWX6TUcFNW0TXikHFdvT876aH9TjYb0calxCZ5P+PqnTz0YNalrQpdLIBLE2lIAQIDBAUGBwgJCgsMxRFVmrtd/T04JgIGwUoHD+0wmlJIwGOB+IO4KQ=="
	got, err := carlokuSealWith(eph, nonce, recipient.PublicKey(), carlokuSealPrefix, carlokuSealInfoV2, aad, []byte("s3kr1t-value"))
	if err != nil || got != want {
		t.Fatalf("v2 envelope drifted from the platform's:\n got:  %s\n want: %s (%v)", got, want, err)
	}
}

// openTestEnvelope is the box's half (appconfig.Open), for round trips.
func openTestEnvelope(t *testing.T, priv *ecdh.PrivateKey, account, app, envB64 string) string {
	t.Helper()
	raw, err := base64.StdEncoding.DecodeString(envB64)
	if err != nil {
		t.Fatal(err)
	}
	info, aad := carlokuSealInfoV1, []byte(nil)
	if strings.HasPrefix(string(raw), carlokuSealPrefix) {
		raw = raw[len(carlokuSealPrefix):]
		info = carlokuSealInfoV2
		if aad, err = carlokuBindingAAD(account, app); err != nil {
			t.Fatal(err)
		}
	}
	ephPub, err := ecdh.P256().NewPublicKey(raw[:65])
	if err != nil {
		t.Fatal(err)
	}
	shared, _ := priv.ECDH(ephPub)
	key, _ := hkdf.Key(sha256.New, shared, nil, info, 32)
	block, _ := aes.NewCipher(key)
	gcm, _ := cipher.NewGCM(block)
	plain, err := gcm.Open(nil, raw[65:77], raw[77:], aad)
	if err != nil {
		t.Fatalf("envelope did not open for %s/%s: %v", account, app, err)
	}
	return string(plain)
}

// A real seal opens for its own binding only, and the fingerprint is the
// platform's KeyFingerprint shape.
func TestCarlokuSealerRoundTrip(t *testing.T) {
	priv, _ := ecdh.P256().GenerateKey(rand.Reader)
	pubB64 := base64.StdEncoding.EncodeToString(priv.PublicKey().Bytes())
	sl, err := newCarlokuSealer(pubB64, "bdr", "eleven")
	if err != nil {
		t.Fatal(err)
	}
	env, err := sl.seal("tok-123")
	if err != nil {
		t.Fatal(err)
	}
	if raw, _ := base64.StdEncoding.DecodeString(env); !strings.HasPrefix(string(raw), "CSB2") {
		t.Fatal("a sealer with an account must write v2")
	}
	if got := openTestEnvelope(t, priv, "bdr", "eleven", env); got != "tok-123" {
		t.Fatalf("opened %q", got)
	}
	if fp := sl.fingerprint(); !strings.HasPrefix(fp, "sha256:") || len(fp) != len("sha256:")+64 {
		t.Fatalf("fingerprint %q", fp)
	}
	v1, _ := newCarlokuSealer(pubB64, "", "eleven")
	env1, _ := v1.seal("x")
	if got := openTestEnvelope(t, priv, "", "", env1); got != "x" {
		t.Fatalf("v1 opened %q", got)
	}
	if _, err := sl.seal(""); err == nil {
		t.Fatal("an empty value was sealed")
	}
}
