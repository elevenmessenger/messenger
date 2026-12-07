package e2ee

// 🤖 v2.go against rastrillo's golden vectors (testdata/rastrillo-golden-v2.json,
// copied verbatim from rastrillo crypto/testdata/golden-v2.json). The sign
// sections, the keypair documents and the scalar-rejection streams belong to
// parts of rastrillo we don't port, so they're decoded but not run here.

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"sync"
	"testing"
)

// rastrilloGoldenV2SHA256 is the file's SHA-256 as rastrillo pins it in its
// own crypto/v2_golden_test.go. When rastrillo re-pins, copy the new file and
// this hash together.
const rastrilloGoldenV2SHA256 = "0b018f77b4a034fd41b4b3f8a55b0add39d72c57c83d78ed267db3530005e5bf"

type goldenV2 struct {
	Keys struct {
		Box []struct {
			Name, Seed, Public string
			KeyID              string `json:"key_id"`
		} `json:"box"`
	} `json:"keys"`
	ContextsRefused []struct {
		Why, Context string
	} `json:"contexts_refused"`
	PublicKeysAccepted []struct {
		Why, Public string
		KeyID       string `json:"key_id"`
	} `json:"public_keys_accepted"`
	PublicKeysRefused []struct{ Why, Public string } `json:"public_keys_refused"`
	SealRefused       []struct{ Why, Public string } `json:"seal_refused"`
	Seal              []struct {
		Name, Recipient, Context, AAD, Plaintext string
		Enc, Info, Sealed                        string
		AEADAAD                                  string `json:"aead_aad"`
	} `json:"seal"`
	OpenRefused []struct {
		Why, Recipient, Context, AAD, Sealed, Error string
	} `json:"open_refused"`
	KEM []struct {
		Name, Seed, Public string
	} `json:"kem"`
}

var loadGoldenV2 = sync.OnceValues(func() (*goldenV2, error) {
	raw, err := os.ReadFile(filepath.Join("testdata", "rastrillo-golden-v2.json"))
	if err != nil {
		return nil, err
	}
	g := new(goldenV2)
	return g, json.Unmarshal(raw, g)
})

func golden(t *testing.T) *goldenV2 {
	t.Helper()
	g, err := loadGoldenV2()
	if err != nil {
		t.Fatalf("rastrillo-golden-v2.json: %v", err)
	}
	return g
}

func unhex(t *testing.T, s string) []byte {
	t.Helper()
	b, err := hex.DecodeString(s)
	if err != nil {
		t.Fatalf("hex %.16q: %v", s, err)
	}
	return b
}

func (g *goldenV2) boxKey(t *testing.T, name string) *BoxKey {
	t.Helper()
	for _, k := range g.Keys.Box {
		if k.Name == name {
			key, err := BoxKeyFromSeed(unhex(t, k.Seed))
			if err != nil {
				t.Fatalf("BoxKeyFromSeed(%s): %v", name, err)
			}
			return key
		}
	}
	t.Fatalf("no box key %q", name)
	return nil
}

func TestGoldenV2IsRastrillosReviewedFile(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("testdata", "rastrillo-golden-v2.json"))
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(raw)
	if got := hex.EncodeToString(sum[:]); got != rastrilloGoldenV2SHA256 {
		t.Fatalf("rastrillo-golden-v2.json has SHA-256 %s, want %s: copy rastrillo's file and its pin together", got, rastrilloGoldenV2SHA256)
	}
	g := golden(t)
	for name, n := range map[string]int{
		"keys.box": len(g.Keys.Box), "contexts_refused": len(g.ContextsRefused),
		"public_keys_accepted": len(g.PublicKeysAccepted), "public_keys_refused": len(g.PublicKeysRefused),
		"seal_refused": len(g.SealRefused), "seal": len(g.Seal), "open_refused": len(g.OpenRefused), "kem": len(g.KEM),
	} {
		if n == 0 {
			t.Errorf("section %s decoded empty: a renamed field?", name)
		}
	}
}

func TestV2BoxKeysFromSeed(t *testing.T) {
	for _, v := range golden(t).Keys.Box {
		key, err := BoxKeyFromSeed(unhex(t, v.Seed))
		if err != nil {
			t.Fatalf("%s: %v", v.Name, err)
		}
		if !bytes.Equal(key.Public(), unhex(t, v.Public)) {
			t.Errorf("%s: public key differs", v.Name)
		}
		if !bytes.Equal(key.Seed(), unhex(t, v.Seed)) {
			t.Errorf("%s: seed does not round-trip", v.Name)
		}
		id, err := BoxKeyIDV2(key.Public())
		if err != nil || hex.EncodeToString(id[:]) != v.KeyID {
			t.Errorf("%s: key id %x, %v; want %s", v.Name, id, err, v.KeyID)
		}
	}
	// The KEM section's public keys are untagged: the same derivation.
	for _, v := range golden(t).KEM {
		key, err := BoxKeyFromSeed(unhex(t, v.Seed))
		if err != nil {
			t.Fatalf("%s: %v", v.Name, err)
		}
		if !bytes.Equal(key.Public()[2:], unhex(t, v.Public)) {
			t.Errorf("%s: public key differs", v.Name)
		}
	}
	if _, err := BoxKeyFromSeed(make([]byte, 31)); err == nil {
		t.Error("a 31-byte seed was accepted")
	}
}

func TestV2PublicKeys(t *testing.T) {
	g := golden(t)
	for _, v := range g.PublicKeysAccepted {
		id, err := BoxKeyIDV2(unhex(t, v.Public))
		if err != nil || hex.EncodeToString(id[:]) != v.KeyID {
			t.Errorf("accepted %q: key id %x, %v", v.Why, id, err)
		}
	}
	for _, v := range g.PublicKeysRefused {
		if ValidBoxPublicKeyV2(unhex(t, v.Public)) {
			t.Errorf("refused %q: accepted as a box key", v.Why)
		}
	}
	for _, v := range g.SealRefused {
		if _, err := SealV2(unhex(t, v.Public), "example/grant/v2", nil, []byte("x")); err == nil {
			t.Errorf("seal_refused %q: sealed", v.Why)
		}
	}
}

func TestV2ContextsRefused(t *testing.T) {
	g := golden(t)
	key := g.boxKey(t, "box-a")
	for _, v := range g.ContextsRefused {
		if _, err := SealV2(key.Public(), v.Context, nil, []byte("x")); !errors.Is(err, errContextV2) {
			t.Errorf("seal, context %q: %v", v.Why, err)
		}
		if _, err := OpenV2(key, v.Context, nil, []byte{2, 1}); !errors.Is(err, errContextV2) {
			t.Errorf("open, context %q: %v", v.Why, err)
		}
	}
}

// TestV2Seal opens each known-answer envelope, checks the info and AAD we
// build are the vector's bytes, and seals a fresh one that opens again
// (HPKE's sender is randomised, so a fresh envelope can't equal the vector).
func TestV2Seal(t *testing.T) {
	g := golden(t)
	for _, v := range g.Seal {
		key := g.boxKey(t, v.Recipient)
		aad, pt, sealed := unhex(t, v.AAD), unhex(t, v.Plaintext), unhex(t, v.Sealed)
		enc := unhex(t, v.Enc)
		if !bytes.Equal(sealInfoV2(v.Context, key.Public()), unhex(t, v.Info)) {
			t.Errorf("%s: info differs", v.Name)
		}
		if !bytes.Equal(sealAADV2(enc, aad), unhex(t, v.AEADAAD)) {
			t.Errorf("%s: AEAD AAD differs", v.Name)
		}
		got, err := OpenV2(key, v.Context, aad, sealed)
		if err != nil || !bytes.Equal(got, pt) {
			t.Errorf("%s: open: %v", v.Name, err)
		}
		fresh, err := SealV2(key.Public(), v.Context, aad, pt)
		if err != nil {
			t.Fatalf("%s: seal: %v", v.Name, err)
		}
		if len(fresh) != SealOverheadV2+len(pt) {
			t.Errorf("%s: sealed %d bytes, want %d", v.Name, len(fresh), SealOverheadV2+len(pt))
		}
		if got, err := OpenV2(key, v.Context, aad, fresh); err != nil || !bytes.Equal(got, pt) {
			t.Errorf("%s: fresh round trip: %v", v.Name, err)
		}
	}
}

func TestV2OpenRefused(t *testing.T) {
	g := golden(t)
	for _, v := range g.OpenRefused {
		_, err := OpenV2(g.boxKey(t, v.Recipient), v.Context, unhex(t, v.AAD), unhex(t, v.Sealed))
		switch v.Error {
		case "unsupported":
			if !errors.Is(err, ErrUnsupportedV2) {
				t.Errorf("%q: %v, want ErrUnsupportedV2", v.Why, err)
			}
		case "refused":
			if !errors.Is(err, errOpenV2) {
				t.Errorf("%q: %v, want the one open error", v.Why, err)
			}
		default:
			t.Errorf("%q: unknown expected error %q", v.Why, v.Error)
		}
	}
}

func TestV2Limits(t *testing.T) {
	key := golden(t).boxKey(t, "box-a")
	if _, err := SealV2(key.Public(), "c", make([]byte, maxAADV2+1), nil); !errors.Is(err, errAADV2) {
		t.Errorf("AAD over the limit: %v", err)
	}
	if _, err := SealV2(key.Public(), "c", nil, make([]byte, maxPlaintextV2+1)); !errors.Is(err, ErrTooLargeV2) {
		t.Errorf("plaintext over the limit: %v", err)
	}
	if _, err := OpenV2(nil, "c", nil, nil); !errors.Is(err, errNoBoxKeyV2) {
		t.Errorf("no key: %v", err)
	}
	sealed, err := SealV2(key.Public(), "a", nil, []byte("x"))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := OpenV2(key, "b", nil, sealed); !errors.Is(err, errOpenV2) {
		t.Errorf("another context opened: %v", err)
	}
}
