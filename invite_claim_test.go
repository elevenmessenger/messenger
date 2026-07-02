package main

import "testing"

// Shared across the invite tests: a claim secret and its stored hash. Creation
// stores testClaimHash; claiming presents testClaimSecret.
const testClaimSecret = "test-claim-secret-vector"

var testClaimHash = hashToken(testClaimSecret)

// Cross-implementation vector: the browser's deriveInvite("AAAAAAAAAAAAAAAAAAAAAA")
// (T = 16 zero bytes, base64url) produces this claim secret + hash. The server must
// accept that secret against that hash — i.e. the client's sha256hex and the
// server's hashToken agree, so real browser claims verify. (Regenerate via:
// node --input-type=module -e "import('./web/static/crypto.js').then(...)")
func TestClaimHashCrossImpl(t *testing.T) {
	const jsClaimSecret = "zgoEhtdOkw8sCcWC7LhWHMItVCulazloEuXRG7hz_Zw"
	const jsClaimHash = "a4553e1d5770adf87427741af0fbcf6e42a223a82403edd6752c0c39fa43a7e3"
	if got := hashToken(jsClaimSecret); got != jsClaimHash {
		t.Fatalf("hashToken(jsClaimSecret) = %q, want %q — JS and Go hashing disagree", got, jsClaimHash)
	}
	if !validClaimSecret(jsClaimHash, jsClaimSecret) {
		t.Fatal("server would reject a browser-derived claim secret")
	}
}

func TestValidClaimSecret(t *testing.T) {
	if !validClaimSecret(hashToken("s"), "s") {
		t.Error("valid preimage rejected")
	}
	for _, bad := range [][2]string{{"", ""}, {"", "s"}, {hashToken("s"), ""}, {hashToken("s"), "wrong"}} {
		if validClaimSecret(bad[0], bad[1]) {
			t.Errorf("validClaimSecret(%q, %q) = true, want false", bad[0], bad[1])
		}
	}
}

// Claiming requires proving knowledge of the invite secret — knowing only the id
// (which the server stores, and a DB thief would have) is not enough.
func TestClaimKeyInviteRequiresSecret(t *testing.T) {
	db := newTestDB(t)
	if err := db.createKeyInvite("inv1", "u1", "", testClaimHash, 0); err != nil {
		t.Fatalf("create: %v", err)
	}
	// A DB thief who only has the stored id can't produce the preimage.
	if _, ok, _ := db.claimKeyInvite("inv1", "dev", "", "wrong-secret"); ok {
		t.Fatal("claim succeeded with the wrong secret")
	}
	if _, ok, _ := db.claimKeyInvite("inv1", "dev", "", ""); ok {
		t.Fatal("claim succeeded with an empty secret")
	}
	// The real invitee (who derived the secret from T in the URL fragment) can.
	tok, ok, err := db.claimKeyInvite("inv1", "dev", "", testClaimSecret)
	if err != nil || !ok || tok == "" {
		t.Fatalf("claim with correct secret: ok=%v err=%v tok=%q", ok, err, tok)
	}
}

// An invite stored without a claim_hash (e.g. created before this migration) is
// unclaimable — we don't fall back to unauthenticated claiming.
func TestClaimKeyInviteRejectsInviteWithoutHash(t *testing.T) {
	db := newTestDB(t)
	if err := db.createKeyInvite("inv2", "u2", "", "", 0); err != nil {
		t.Fatalf("create: %v", err)
	}
	if _, ok, _ := db.claimKeyInvite("inv2", "dev", "", testClaimSecret); ok {
		t.Fatal("claimed an invite that has no claim_hash")
	}
}
