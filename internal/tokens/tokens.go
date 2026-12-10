// Package tokens mints random bearer tokens and hashes them for storage.
package tokens

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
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
