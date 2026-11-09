package main

import "testing"

// 🤖 The rest of the package's tests exercise beta and stable as real rungs
// (bake windows, promotion, per-space picks), so they run with edgeOnly off.
// TestEdgeOnlyFollowsEdge below turns it back on for itself.
func init() { edgeOnly = false }

func TestEdgeOnlyFollowsEdge(t *testing.T) {
	edgeOnly = true
	defer func() { edgeOnly = false }()

	for _, c := range []string{"edge", "beta", "stable"} {
		if got := followedChannel(c); got != "edge" {
			t.Errorf("followedChannel(%q) = %q, want edge", c, got)
		}
	}
	// The control plane's opt-out still opts out.
	if got := followedChannel("off"); got != "off" {
		t.Errorf("followedChannel(off) = %q, want off", got)
	}

	// A space whose admin picked stable follows edge, and keeps its pick.
	_, s := newTestServer(t)
	if err := s.db.setUpdateChannel("stable"); err != nil {
		t.Fatal(err)
	}
	if got := s.db.updateChannel(); got != "edge" {
		t.Errorf("updateChannel() = %q with edgeOnly, want edge", got)
	}
	if v, _, _ := s.db.getConfig("update_channel"); v != "stable" {
		t.Errorf("stored pick = %q, want stable kept", v)
	}
	edgeOnly = false
	if got := s.db.updateChannel(); got != "stable" {
		t.Errorf("updateChannel() = %q with edgeOnly off, want the pick back", got)
	}
}
