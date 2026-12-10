package messenger

import (
	"testing"

	"lchat/internal/release"
)

// 🤖 The rest of the package's tests exercise beta and stable as real rungs
// (bake windows, promotion, per-space picks), so they run with release.EdgeOnly off.
// TestEdgeOnlyFollowsEdge below turns it back on for itself.
func init() { release.EdgeOnly = false }

func TestEdgeOnlyFollowsEdge(t *testing.T) {
	release.EdgeOnly = true
	defer func() { release.EdgeOnly = false }()

	for _, c := range []string{"edge", "beta", "stable"} {
		if got := release.FollowedChannel(c); got != "edge" {
			t.Errorf("release.FollowedChannel(%q) = %q, want edge", c, got)
		}
	}
	// The control plane's opt-out still opts out.
	if got := release.FollowedChannel("off"); got != "off" {
		t.Errorf("release.FollowedChannel(off) = %q, want off", got)
	}

	// A space whose admin picked stable follows edge, and keeps its pick.
	_, s := newTestServer(t)
	if err := s.db.setUpdateChannel("stable"); err != nil {
		t.Fatal(err)
	}
	if got := s.db.updateChannel(); got != "edge" {
		t.Errorf("updateChannel() = %q with release.EdgeOnly, want edge", got)
	}
	if v, _, _ := s.db.getConfig("update_channel"); v != "stable" {
		t.Errorf("stored pick = %q, want stable kept", v)
	}
	release.EdgeOnly = false
	if got := s.db.updateChannel(); got != "stable" {
		t.Errorf("updateChannel() = %q with release.EdgeOnly off, want the pick back", got)
	}
}
