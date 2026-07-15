package main

// 🤖 The recovery wrap's crypto (docs/operator-vault-migration.md R1, #995) —
// the passphrase-derived, any-machine break-glass. Pure Go, no cgo: this is the
// path that MUST work on a fresh Mac, a Linux box, or a CGO_ENABLED=0 build,
// with no keychain and no authenticator. It reproduces vaultcrypto.js's
// deriveRecoveryKEK / wrapVaultPrivRecovery byte-for-byte (PBKDF2-SHA256,
// self-describing salt(16)||iv(12)||ct), pinned by test/recovery-vector.json so
// a wrap minted in the browser opens here and vice-versa.

import (
	"crypto/rand"
	"crypto/sha256"
	"fmt"

	"golang.org/x/crypto/pbkdf2"

	"lchat/internal/e2ee"
)

// vaultRecoveryIters must equal vaultcrypto.js VAULT_RECOVERY_ITERS.
const vaultRecoveryIters = 600000
const recoverySaltLen = 16

// deriveRecoveryKEK stretches a passphrase (+ salt) into the 32-byte AES-GCM KEK.
func deriveRecoveryKEK(passphrase string, salt []byte) []byte {
	return pbkdf2.Key([]byte(passphrase), salt, vaultRecoveryIters, 32, sha256.New)
}

// wrapVaultPrivRecovery mints a fresh salt and wraps the vault private key
// (pkcs8, base64url) → base64url( salt(16) || iv(12) || ct ).
func wrapVaultPrivRecovery(privB64, passphrase string) (string, error) {
	salt := make([]byte, recoverySaltLen)
	if _, err := rand.Read(salt); err != nil {
		return "", err
	}
	priv, err := e2ee.B64uDecode(privB64)
	if err != nil {
		return "", err
	}
	body, err := e2ee.EncryptBytes(deriveRecoveryKEK(passphrase, salt), priv) // iv||ct
	if err != nil {
		return "", err
	}
	return e2ee.B64uEncode(append(salt, body...)), nil
}

// unwrapVaultPrivRecovery peels the salt, re-derives the KEK, and unwraps. A
// wrong passphrase fails AES-GCM authentication — never a wrong-but-accepted key.
func unwrapVaultPrivRecovery(wrappedB64, passphrase string) (string, error) {
	buf, err := e2ee.B64uDecode(wrappedB64)
	if err != nil {
		return "", err
	}
	if len(buf) < recoverySaltLen+12 {
		return "", fmt.Errorf("recovery wrap too short")
	}
	salt, body := buf[:recoverySaltLen], buf[recoverySaltLen:]
	priv, err := e2ee.DecryptBytes(deriveRecoveryKEK(passphrase, salt), body)
	if err != nil {
		return "", err
	}
	return e2ee.B64uEncode(priv), nil
}
