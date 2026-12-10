// Package tokens mints random bearer tokens and hashes them for storage.
package tokens

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"net/http"
)

// 🤖 Hash is the hex SHA-256 of t. Servers store only this, never the token,
// so a leaked database yields no usable credential.
func Hash(t string) string {
	h := sha256.Sum256([]byte(t))
	return hex.EncodeToString(h[:])
}

// New returns 32 random bytes as unpadded base64url.
func New() (string, error) {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(b), nil
}

// Equal reports, in constant time, whether token hashes to wantHash. An empty
// token never matches.
func Equal(token, wantHash string) bool {
	return token != "" && subtle.ConstantTimeCompare([]byte(Hash(token)), []byte(wantHash)) == 1
}

// Bearer pulls the token out of "Authorization: Bearer <t>" ("" if absent).
func Bearer(r *http.Request) string {
	const p = "Bearer "
	h := r.Header.Get("Authorization")
	if len(h) > len(p) && h[:len(p)] == p {
		return h[len(p):]
	}
	return ""
}
