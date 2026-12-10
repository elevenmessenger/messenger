package setupinvite

import (
	"testing"
)

// The Go derivation must match crypto.js deriveInvite exactly, or a link minted
// by add-instance would be unclaimable in the browser. The expected values are a
// vector computed by the real crypto.js (node, WebCrypto) for T = bytes 0x00..0x0f.
func TestDeriveInvitePartsMatchesCryptoJS(t *testing.T) {
	id, claimSecret, claimHash, err := DeriveParts("AAECAwQFBgcICQoLDA0ODw")
	if err != nil {
		t.Fatalf("derive: %v", err)
	}
	if id != "5ReoOHe_g9MBI9A925thvq4BM7NNXPgx3tOzReMa6A4" {
		t.Fatalf("id mismatch: %s", id)
	}
	if claimSecret != "Kog7DRX7AZVY-PF5H-8FjH7Oc6BOPacaZjLLRzJ9Q_g" {
		t.Fatalf("claimSecret mismatch: %s", claimSecret)
	}
	if claimHash != "79b97fffe2f562bc4a5c6e6ab76147447aff96fd553fc4b1cd6cb83a537c0caa" {
		t.Fatalf("claimHash mismatch: %s", claimHash)
	}
}
