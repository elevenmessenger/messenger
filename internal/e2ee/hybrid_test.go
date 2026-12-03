package e2ee

import (
	"encoding/json"
	"errors"
	"os"
	"testing"
)

// pqVectors mirrors testdata/pq-vectors.json (test/gen-pq-vectors.mjs).
type pqVectors struct {
	PQKeys []struct {
		Seed      string `json:"seed"`
		PublicKey string `json:"publicKey"`
	} `json:"pqKeys"`
	ThreadWraps []struct {
		PrivKey   string `json:"privKey"`
		PubKey    string `json:"pubKey"`
		PQPriv    string `json:"pqPriv"`
		PQPub     string `json:"pqPub"`
		ThreadKey string `json:"threadKey"`
		Wrapped   string `json:"wrapped"`
	} `json:"threadWraps"`
	Seals []struct {
		PrivKey   string          `json:"privKey"`
		PQPriv    string          `json:"pqPriv"`
		Plaintext json.RawMessage `json:"plaintext"`
		Sealed    string          `json:"sealed"`
	} `json:"seals"`
}

func loadPQVectors(t *testing.T) pqVectors {
	t.Helper()
	raw, err := os.ReadFile("testdata/pq-vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var v pqVectors
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	if len(v.PQKeys) == 0 || len(v.ThreadWraps) == 0 || len(v.Seals) == 0 {
		t.Fatal("pq-vectors.json is missing a section")
	}
	return v
}

// The JS seed format (noble) and crypto/mlkem's must agree, or every key
// generated in a browser would be unusable here.
func TestPQVectorsSeedToPublic(t *testing.T) {
	for i, c := range loadPQVectors(t).PQKeys {
		got, err := PQPublicFromPrivate(c.Seed)
		if err != nil {
			t.Fatalf("case %d: %v", i, err)
		}
		if got != c.PublicKey {
			t.Errorf("case %d: seed derives a different encapsulation key", i)
		}
	}
}

func TestPQVectorsThreadWraps(t *testing.T) {
	for i, c := range loadPQVectors(t).ThreadWraps {
		got, err := UnwrapThreadKeyPQ(c.Wrapped, c.PrivKey, c.PQPriv)
		if err != nil {
			t.Fatalf("case %d: unwrap JS hybrid wrap: %v", i, err)
		}
		if got != c.ThreadKey {
			t.Errorf("case %d: thread key mismatch", i)
		}
		// Reverse direction with the JS-generated keys: Go wraps, Go opens.
		rewrapped, err := WrapThreadKeyHybrid(c.ThreadKey, c.PubKey, c.PQPub)
		if err != nil {
			t.Fatalf("case %d: wrap to JS keys: %v", i, err)
		}
		back, err := UnwrapThreadKeyPQ(rewrapped, c.PrivKey, c.PQPriv)
		if err != nil || back != c.ThreadKey {
			t.Errorf("case %d: rewrap round-trip: %v", i, err)
		}
		// The classic entry point refuses a hybrid blob with a typed reason.
		if _, err := UnwrapThreadKey(c.Wrapped, c.PrivKey); !errors.Is(err, ErrNoPQKey) {
			t.Errorf("case %d: classic unwrap of hybrid blob: got %v, want ErrNoPQKey", i, err)
		}
	}
}

func TestPQVectorsSeals(t *testing.T) {
	for i, c := range loadPQVectors(t).Seals {
		var got json.RawMessage
		if err := OpenSealedPQ(c.Sealed, c.PrivKey, c.PQPriv, &got); err != nil {
			t.Fatalf("case %d: open JS hybrid seal: %v", i, err)
		}
		if !jsonEqual(t, got, c.Plaintext) {
			t.Errorf("case %d: got %s, want %s", i, got, c.Plaintext)
		}
	}
}

func TestHybridClassicStillOpensAndTamperFails(t *testing.T) {
	user, err := GenerateUserKeypair()
	if err != nil {
		t.Fatal(err)
	}
	pq, err := GeneratePQKeypair()
	if err != nil {
		t.Fatal(err)
	}
	tk := B64uEncode(make([]byte, 32))

	classic, err := WrapThreadKey(tk, user.PublicKey)
	if err != nil {
		t.Fatal(err)
	}
	if got, err := UnwrapThreadKeyPQ(classic, user.PrivateKey, pq.PrivateKey); err != nil || got != tk {
		t.Fatalf("classic blob via PQ entry point: %v", err)
	}

	hybrid, err := WrapThreadKeyHybrid(tk, user.PublicKey, pq.PublicKey)
	if err != nil {
		t.Fatal(err)
	}
	buf, _ := B64uDecode(hybrid)
	if buf[0] != hybridV2 || len(buf) != hybridHeaderLen+12+32+16 {
		t.Fatalf("hybrid shape: first byte %#x, len %d", buf[0], len(buf))
	}
	for _, at := range []int{40, 500, hybridHeaderLen - 1, len(buf) - 1} {
		bad := append([]byte(nil), buf...)
		bad[at] ^= 1
		if _, err := UnwrapThreadKeyPQ(B64uEncode(bad), user.PrivateKey, pq.PrivateKey); err == nil {
			t.Errorf("flipping byte %d still opened", at)
		}
	}
	other, _ := GeneratePQKeypair()
	if _, err := UnwrapThreadKeyPQ(hybrid, user.PrivateKey, other.PrivateKey); err == nil {
		t.Error("wrong ML-KEM key opened the wrap")
	}
}
