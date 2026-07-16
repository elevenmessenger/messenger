package activator

import (
	"strings"
	"testing"
)

// The key IS the membership record (one LIST, no GETs), so the encoding must
// round-trip any peer URL and reject foreign objects.
func TestHeartbeatKeyRoundTrip(t *testing.T) {
	for _, peer := range []string{
		"http://10.0.0.5:8080",
		"https://box-a.internal",
		"https://box-b.mesh.example.com:8443",
	} {
		leaf := encodeHeartbeatKey(peer)
		if got, err := decodeHeartbeatKey(leaf); err != nil || got != peer {
			t.Fatalf("round-trip %q: got %q, %v", peer, got, err)
		}
	}
	// A foreign object's key leaf must fail decode (List skips it) rather than
	// turn into a phantom member.
	if _, err := decodeHeartbeatKey("not/base64!"); err == nil {
		t.Fatal("garbage key leaf decoded without error")
	}
}

// statsKey must live under a SIBLING prefix, never collide with (or nest
// inside) the membership heartbeat's own key — the hot membership List path
// must never accidentally pick up a stats object.
func TestStatsKeySibling(t *testing.T) {
	s := &HeartbeatStore{prefix: "prod"}
	peer := "https://box-b.internal"

	hbKey := s.key(peer)
	statsKey := s.statsKey(peer)

	if statsKey == hbKey {
		t.Fatal("stats key must differ from the membership heartbeat key")
	}
	if strings.HasPrefix(statsKey, s.prefix+"/") {
		t.Fatalf("stats key %q must not live under the plain membership prefix %q", statsKey, s.prefix)
	}
	if !strings.HasPrefix(statsKey, s.prefix+"-stats/") {
		t.Fatalf("stats key %q should live under %q", statsKey, s.prefix+"-stats/")
	}
}

// domainsKey, like statsKey, is a SIBLING of the membership heartbeat — its own
// prefix, never nested under the plain membership prefix, so the hot List path
// never picks up a domains object as a phantom member. It must also be distinct
// from the stats sibling.
func TestDomainsKeySibling(t *testing.T) {
	s := &HeartbeatStore{prefix: "prod"}
	peer := "https://box-b.internal"

	hbKey := s.key(peer)
	domKey := s.domainsKey(peer)

	if domKey == hbKey || domKey == s.statsKey(peer) {
		t.Fatalf("domains key %q must differ from the heartbeat and stats keys", domKey)
	}
	if strings.HasPrefix(domKey, s.prefix+"/") {
		t.Fatalf("domains key %q must not live under the plain membership prefix %q", domKey, s.prefix)
	}
	if !strings.HasPrefix(domKey, s.prefix+"-domains/") {
		t.Fatalf("domains key %q should live under %q", domKey, s.prefix+"-domains/")
	}
	// The leaf is the same base64url(peer) encoding, so it round-trips like the
	// heartbeat key — a domains object is unambiguously attributable to its box.
	leaf := domKey[len(s.prefix+"-domains/"):]
	if got, err := decodeHeartbeatKey(leaf); err != nil || got != peer {
		t.Fatalf("domains key leaf round-trip: got %q, %v", got, err)
	}
}
