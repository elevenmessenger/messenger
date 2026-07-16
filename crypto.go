package main

// 🤖 Server-side sealing. This is the load-bearing half of Jelly's encryption
// model (docs/jelly-on-eleven.md): the server holds only the team's PUBLIC
// key, and seals every piece of content to it the moment ingest processing is
// done. The matching private key lives in members' browsers (it rides invite
// links' #fragments, never a request body), so nothing stored here can be
// opened server-side. The wire format is crypto.js's ECIES shape —
// base64url( ephPub(65) || iv(12) || ciphertext ) with P-256 ECDH → HKDF-SHA256
// → AES-256-GCM — so the browser opens blobs with the same few lines it uses
// for key unwrapping in Eleven.

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"

	"golang.org/x/crypto/hkdf"
)

// sealInfo domain-separates Jelly's ECIES derivation from Eleven's
// ("lchat-thread-wrap"). crypto.js carries the same constant.
const sealInfo = "jelly-seal"

func b64url(b []byte) string  { return base64.RawURLEncoding.EncodeToString(b) }
func b64urlDecode(s string) ([]byte, error) {
	// Tolerate padded/standard alphabets the way crypto.js's b64urlToBytes does.
	for _, enc := range []*base64.Encoding{base64.RawURLEncoding, base64.RawStdEncoding, base64.URLEncoding, base64.StdEncoding} {
		if b, err := enc.DecodeString(s); err == nil {
			return b, nil
		}
	}
	return nil, fmt.Errorf("bad base64")
}

// eciesAESKey derives the AES-GCM key for one ECDH shared secret. WebCrypto's
// deriveBits returns the shared point's X coordinate, which is exactly what
// crypto/ecdh's ECDH() yields — so both sides feed identical IKM to HKDF.
func eciesAESKey(priv *ecdh.PrivateKey, pub *ecdh.PublicKey) ([]byte, error) {
	secret, err := priv.ECDH(pub)
	if err != nil {
		return nil, err
	}
	key := make([]byte, 32)
	if _, err := io.ReadFull(hkdf.New(sha256.New, secret, nil, []byte(sealInfo)), key); err != nil {
		return nil, err
	}
	return key, nil
}

func gcmSeal(key, plaintext []byte) ([]byte, error) {
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	iv := make([]byte, 12)
	if _, err := rand.Read(iv); err != nil {
		return nil, err
	}
	return append(iv, gcm.Seal(nil, iv, plaintext, nil)...), nil
}

func gcmOpen(key, blob []byte) ([]byte, error) {
	if len(blob) < 13 {
		return nil, fmt.Errorf("blob too short")
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	return gcm.Open(nil, blob[:12], blob[12:], nil)
}

// sealBytes seals plaintext to a team public key (65-byte uncompressed P-256
// point, base64url). Output: base64url( ephPub(65) || iv(12) || ct ).
func sealBytes(teamPubB64 string, plaintext []byte) (string, error) {
	pubRaw, err := b64urlDecode(teamPubB64)
	if err != nil {
		return "", fmt.Errorf("team public key: %w", err)
	}
	pub, err := ecdh.P256().NewPublicKey(pubRaw)
	if err != nil {
		return "", fmt.Errorf("team public key: %w", err)
	}
	eph, err := ecdh.P256().GenerateKey(rand.Reader)
	if err != nil {
		return "", err
	}
	key, err := eciesAESKey(eph, pub)
	if err != nil {
		return "", err
	}
	body, err := gcmSeal(key, plaintext)
	if err != nil {
		return "", err
	}
	return b64url(append(eph.PublicKey().Bytes(), body...)), nil
}

// sealJSON seals any JSON-serialisable value — the shape every content column
// stores (message bodies, subjects, contact names, comments).
func sealJSON(teamPubB64 string, v any) (string, error) {
	pt, err := json.Marshal(v)
	if err != nil {
		return "", err
	}
	return sealBytes(teamPubB64, pt)
}

// openSealed is the decrypt side. The serving path never calls it — the server
// has no private key. It exists for tests and for the demo CLI, which mints a
// team keypair, seals fixtures, and throws the private half away after
// printing the sign-in links. Private keys travel as PKCS#8 (crypto.js's
// format for keypair private halves), so one fragment string works on both
// sides.
func openSealed(privPKCS8 []byte, sealedB64 string) ([]byte, error) {
	buf, err := b64urlDecode(sealedB64)
	if err != nil {
		return nil, err
	}
	if len(buf) < 65+13 {
		return nil, fmt.Errorf("sealed blob too short")
	}
	ephPub, err := ecdh.P256().NewPublicKey(buf[:65])
	if err != nil {
		return nil, err
	}
	priv, err := parseECDHPrivate(privPKCS8)
	if err != nil {
		return nil, err
	}
	key, err := eciesAESKey(priv, ephPub)
	if err != nil {
		return nil, err
	}
	return gcmOpen(key, buf[65:])
}

// hashToken is the only form in which bearer secrets (member tokens, the admin
// token, webhook tokens) touch the database — same posture as Eleven's admin
// token: auth material, never key material.
func hashToken(tok string) string {
	sum := sha256.Sum256([]byte(tok))
	return hex.EncodeToString(sum[:])
}

func randomToken() string {
	b := make([]byte, 24)
	if _, err := rand.Read(b); err != nil {
		panic(err) // the CSPRNG failing is not a recoverable state
	}
	return b64url(b)
}

func parseECDHPrivate(pkcs8 []byte) (*ecdh.PrivateKey, error) {
	k, err := x509.ParsePKCS8PrivateKey(pkcs8)
	if err != nil {
		return nil, err
	}
	ec, ok := k.(*ecdsa.PrivateKey)
	if !ok {
		return nil, fmt.Errorf("not an EC private key")
	}
	return ec.ECDH()
}

// newTeamKeypair mints the team keypair: the public half is stored and used
// for sealing; the private half is returned as PKCS#8 so callers can put it
// in a link #fragment and forget it. Only bootstrap paths (demo CLI,
// first-member setup) ever see it.
func newTeamKeypair() (pubB64 string, privPKCS8 []byte, err error) {
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return "", nil, err
	}
	der, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		return "", nil, err
	}
	pub, err := priv.PublicKey.ECDH()
	if err != nil {
		return "", nil, err
	}
	return b64url(pub.Bytes()), der, nil
}
