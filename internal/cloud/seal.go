package cloud

// 🤖 Sealing a secret for a Carloku settings bundle (docs/cloud-on-carloku.md
// § Create). A new space's admin token, web-push keys, meter token and push
// relay token go into its bundle as sealed values, and only a fleet box
// holding the fleet's private secrets key can open them. Cloud never holds
// that key: it seals to the public half the console serves
// (`secrets_pubkey`), exactly as `carlos secrets set` does on an operator's
// machine.
//
// The format is the platform's (internal/appconfig/crypto.go in
// carlosframework/platform), which we can't import (internal package), so it
// is reimplemented here and pinned to the platform's own golden vectors in
// cloud_seal_test.go. A drift in either copy fails those tests, not a box at
// render time.
//
//	v1 (unbound): ephPub(65) || nonce(12) || AES-256-GCM(ciphertext+tag)
//	v2 (bound):   "CSB2" || ephPub(65) || nonce(12) || ciphertext, with the
//	              (account, app) authenticated as associated data
//
// The key is HKDF-SHA256 over the ECDH P-256 shared secret, no salt, info
// "carlos-secrets-v1" or "carlos-secrets-v2". All base64 (standard alphabet).
// An app placed on a fleet (app eleven is) only accepts v2, and every sealed
// var must name the key it was sealed to (sealed_to: "sha256:<hex of the
// public key's SEC1 bytes>"), so the console can refuse a value no box opens.

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/hkdf"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"strings"
)

const (
	carlokuSealInfoV1 = "carlos-secrets-v1"
	carlokuSealInfoV2 = "carlos-secrets-v2"
	carlokuSealPrefix = "CSB2"
)

// carlokuSealer seals values for one app's bundles. account is the account
// sqid the console names in secrets_account; empty means the console wants
// v1 (an app placed nowhere, with bound sealing off).
type carlokuSealer struct {
	pub     *ecdh.PublicKey
	account string
	app     string
}

func newCarlokuSealer(pubB64, account, app string) (*carlokuSealer, error) {
	raw, err := base64.StdEncoding.DecodeString(strings.TrimSpace(pubB64))
	if err != nil {
		return nil, fmt.Errorf("secrets_pubkey: invalid base64: %w", err)
	}
	pub, err := ecdh.P256().NewPublicKey(raw)
	if err != nil {
		return nil, fmt.Errorf("secrets_pubkey: %w", err)
	}
	return &carlokuSealer{pub: pub, account: account, app: app}, nil
}

// fingerprint is the sealed_to value: what the console compares against the
// key the app's boxes hold.
func (s *carlokuSealer) fingerprint() string {
	sum := sha256.Sum256(s.pub.Bytes())
	return "sha256:" + hex.EncodeToString(sum[:])
}

// seal returns one envelope for plaintext, v2 when the console named an
// account, else v1. An empty value is refused: the console refuses it too
// (an empty secret is almost always a substitution that produced nothing).
func (s *carlokuSealer) seal(plaintext string) (string, error) {
	if plaintext == "" {
		return "", errors.New("refusing to seal an empty value")
	}
	eph, err := ecdh.P256().GenerateKey(rand.Reader)
	if err != nil {
		return "", err
	}
	nonce := make([]byte, 12)
	if _, err := io.ReadFull(rand.Reader, nonce); err != nil {
		return "", err
	}
	if s.account == "" {
		return carlokuSealWith(eph, nonce, s.pub, "", carlokuSealInfoV1, nil, []byte(plaintext))
	}
	aad, err := carlokuBindingAAD(s.account, s.app)
	if err != nil {
		return "", err
	}
	return carlokuSealWith(eph, nonce, s.pub, carlokuSealPrefix, carlokuSealInfoV2, aad, []byte(plaintext))
}

// carlokuBindingAAD is the v2 associated data: each of the prefix, account
// and app as a big-endian uint32 length then its bytes, so no two bindings
// encode alike.
func carlokuBindingAAD(account, app string) ([]byte, error) {
	if account == "" || app == "" {
		return nil, fmt.Errorf("envelope binding: account and app are required (got %q/%q)", account, app)
	}
	var out []byte
	for _, f := range []string{carlokuSealPrefix, account, app} {
		out = binary.BigEndian.AppendUint32(out, uint32(len(f)))
		out = append(out, f...)
	}
	return out, nil
}

// carlokuSealWith is the sealing core with the ephemeral key and nonce
// supplied: the seam the golden vectors use.
func carlokuSealWith(eph *ecdh.PrivateKey, nonce []byte, pub *ecdh.PublicKey, prefix, info string, aad, plaintext []byte) (string, error) {
	shared, err := eph.ECDH(pub)
	if err != nil {
		return "", err
	}
	key, err := hkdf.Key(sha256.New, shared, nil, info, 32)
	if err != nil {
		return "", err
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return "", err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return "", err
	}
	out := append([]byte(prefix), eph.PublicKey().Bytes()...)
	out = append(out, nonce...)
	out = gcm.Seal(out, nonce, plaintext, aad)
	return base64.StdEncoding.EncodeToString(out), nil
}
