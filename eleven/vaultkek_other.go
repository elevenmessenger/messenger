//go:build !(darwin && cgo)

package main

import "fmt"

// 🤖 vaultKEK is the biometric end of `eleven vault` on builds without the
// macOS keychain (non-darwin, or CGO_ENABLED=0): every vault KEK operation
// refuses loudly rather than degrading to an unguarded key on disk — a vault
// KEK that doesn't cost a biometric isn't the feature (docs/locked-vaults.md).
// The darwin+cgo implementation lives in vaultkek_darwin.go.
func vaultKEK(account string, create bool) ([]byte, error) {
	return nil, fmt.Errorf("vault unlock needs the macOS keychain (Touch ID) — this build has no biometric store (build with cgo on macOS)")
}
