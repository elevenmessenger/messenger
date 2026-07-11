package activator

import "testing"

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
