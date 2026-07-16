package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"
)

// linkFixture is a well-shaped mint body. The server treats id / wrapped /
// claim_hash as opaque (all crypto is client-side), so tests use stand-ins:
// what's under test is the mint→claim lifecycle, not the derivations (those
// are pinned cross-platform in home/test/homelink.test.mjs + HomeLinkTests).
func linkFixture(n int) (id, wrapped, claimSecret, claimHash string) {
	id = fmt.Sprintf("link-id-%02d-%s", n, strings.Repeat("x", 24))
	wrapped = strings.Repeat("A", 64)
	claimSecret = fmt.Sprintf("claim-secret-%02d", n)
	return id, wrapped, claimSecret, hashToken(claimSecret)
}

func mintBody(id, wrapped, claimHash string) []byte {
	b, _ := json.Marshal(map[string]string{"id": id, "wrapped": wrapped, "claim_hash": claimHash})
	return b
}

func claimBody(id, claim string) []byte {
	b, _ := json.Marshal(map[string]string{"id": id, "claim": claim})
	return b
}

func TestDeviceLinkMintRequiresAuth(t *testing.T) {
	ts, _ := newTestServer(t)
	id, wrapped, _, claimHash := linkFixture(0)
	if r := do(t, "POST", ts.URL+"/api/device-links", "", nil, mintBody(id, wrapped, claimHash)); r.StatusCode != http.StatusUnauthorized {
		t.Fatalf("no token: want 401, got %d", r.StatusCode)
	}
}

func TestDeviceLinkMintShapes(t *testing.T) {
	ts, s := newTestServer(t)
	_, tok := seedUser(t, s)
	id, wrapped, _, claimHash := linkFixture(0)
	for name, body := range map[string][]byte{
		"empty":         nil,
		"no id":         mintBody("", wrapped, claimHash),
		"id not b64url": mintBody("has spaces!!"+strings.Repeat("x", 20), wrapped, claimHash),
		"short id":      mintBody("tiny", wrapped, claimHash),
		"no wrapped":    mintBody(id, "", claimHash),
		"huge wrapped":  mintBody(id, strings.Repeat("A", maxWrappedBytes+1), claimHash),
		"bad hash":      mintBody(id, wrapped, "not-hex"),
	} {
		if r := do(t, "POST", ts.URL+"/api/device-links", tok, nil, body); r.StatusCode != http.StatusBadRequest {
			t.Fatalf("%s: want 400, got %d", name, r.StatusCode)
		}
	}
}

func TestDeviceLinkClaimLifecycle(t *testing.T) {
	ts, s := newTestServer(t)
	_, tok := seedUser(t, s)
	id, wrapped, claimSecret, claimHash := linkFixture(0)

	if r := do(t, "POST", ts.URL+"/api/device-links", tok, nil, mintBody(id, wrapped, claimHash)); r.StatusCode != http.StatusCreated {
		t.Fatalf("mint: want 201, got %d", r.StatusCode)
	}

	// A wrong claim secret is a uniform 404 — and must NOT burn the link
	// (someone who learned the id alone can't deny the real device).
	if r := do(t, "POST", ts.URL+"/api/device-links/claim", "", nil, claimBody(id, "wrong")); r.StatusCode != http.StatusNotFound {
		t.Fatalf("wrong claim: want 404, got %d", r.StatusCode)
	}

	r := do(t, "POST", ts.URL+"/api/device-links/claim", "", nil, claimBody(id, claimSecret))
	if r.StatusCode != http.StatusOK {
		t.Fatalf("claim: want 200, got %d", r.StatusCode)
	}
	var out struct{ Wrapped, Token string }
	raw, _ := io.ReadAll(r.Body)
	if err := json.Unmarshal(raw, &out); err != nil {
		t.Fatalf("bad json: %v", err)
	}
	if out.Wrapped != wrapped {
		t.Fatalf("claim returned wrong wrapped payload")
	}
	// The minted token is a real device token: it authenticates.
	if r := do(t, "GET", ts.URL+"/api/devices", out.Token, nil, nil); r.StatusCode != http.StatusOK {
		t.Fatalf("claimed token doesn't authenticate: got %d", r.StatusCode)
	}

	// Single-use: the same claim never works twice.
	if r := do(t, "POST", ts.URL+"/api/device-links/claim", "", nil, claimBody(id, claimSecret)); r.StatusCode != http.StatusNotFound {
		t.Fatalf("second claim: want 404, got %d", r.StatusCode)
	}
}

func TestDeviceLinkExpiry(t *testing.T) {
	ts, s := newTestServer(t)
	_, tok := seedUser(t, s)
	id, wrapped, claimSecret, claimHash := linkFixture(0)
	if r := do(t, "POST", ts.URL+"/api/device-links", tok, nil, mintBody(id, wrapped, claimHash)); r.StatusCode != http.StatusCreated {
		t.Fatalf("mint: want 201, got %d", r.StatusCode)
	}
	// Jump the clock past the TTL: the link is purged, the claim is a 404.
	s.links.now = func() time.Time { return time.Now().Add(deviceLinkTTL + time.Minute) }
	if r := do(t, "POST", ts.URL+"/api/device-links/claim", "", nil, claimBody(id, claimSecret)); r.StatusCode != http.StatusNotFound {
		t.Fatalf("expired claim: want 404, got %d", r.StatusCode)
	}
}

func TestDeviceLinkPerUserCap(t *testing.T) {
	ts, s := newTestServer(t)
	_, tok := seedUser(t, s)
	for i := 0; i < deviceLinkPerUser; i++ {
		id, wrapped, _, claimHash := linkFixture(i)
		if r := do(t, "POST", ts.URL+"/api/device-links", tok, nil, mintBody(id, wrapped, claimHash)); r.StatusCode != http.StatusCreated {
			t.Fatalf("mint %d: want 201, got %d", i, r.StatusCode)
		}
	}
	id, wrapped, _, claimHash := linkFixture(99)
	if r := do(t, "POST", ts.URL+"/api/device-links", tok, nil, mintBody(id, wrapped, claimHash)); r.StatusCode != http.StatusTooManyRequests {
		t.Fatalf("over per-user cap: want 429, got %d", r.StatusCode)
	}
	// Another user is unaffected by the first one's cap.
	_, tok2 := seedUser(t, s)
	if r := do(t, "POST", ts.URL+"/api/device-links", tok2, nil, mintBody(id, wrapped, claimHash)); r.StatusCode != http.StatusCreated {
		t.Fatalf("other user mint: want 201, got %d", r.StatusCode)
	}
}

func TestDeviceLinkIDNeverClobberedAcrossUsers(t *testing.T) {
	ts, s := newTestServer(t)
	_, tok := seedUser(t, s)
	_, tok2 := seedUser(t, s)
	id, wrapped, claimSecret, claimHash := linkFixture(0)

	if r := do(t, "POST", ts.URL+"/api/device-links", tok, nil, mintBody(id, wrapped, claimHash)); r.StatusCode != http.StatusCreated {
		t.Fatalf("mint: want 201, got %d", r.StatusCode)
	}
	// Another user re-minting the same id is refused — the original survives.
	other := hashToken("attacker-claim")
	if r := do(t, "POST", ts.URL+"/api/device-links", tok2, nil, mintBody(id, strings.Repeat("B", 64), other)); r.StatusCode != http.StatusTooManyRequests {
		t.Fatalf("cross-user re-mint: want 429, got %d", r.StatusCode)
	}
	// The same user re-minting (an idempotent retry) is fine.
	if r := do(t, "POST", ts.URL+"/api/device-links", tok, nil, mintBody(id, wrapped, claimHash)); r.StatusCode != http.StatusCreated {
		t.Fatalf("same-user re-mint: want 201, got %d", r.StatusCode)
	}
	if r := do(t, "POST", ts.URL+"/api/device-links/claim", "", nil, claimBody(id, claimSecret)); r.StatusCode != http.StatusOK {
		t.Fatalf("claim after retry: want 200, got %d", r.StatusCode)
	}
}

func TestDeviceLinkPageServes(t *testing.T) {
	ts, _ := newTestServer(t)
	r := do(t, "GET", ts.URL+"/link", "", nil, nil)
	if r.StatusCode != http.StatusOK {
		t.Fatalf("/link: want 200, got %d", r.StatusCode)
	}
	raw, _ := io.ReadAll(r.Body)
	if !strings.Contains(string(raw), "sign-in link") {
		t.Fatalf("/link page missing expected copy")
	}
}
