package main

import (
	"strings"
	"testing"
)

// TestEmbeddedUnits guards the embedded systemd units against drift — the
// instance template must carry the EnvironmentFile add-instance relies on.
func TestEmbeddedUnits(t *testing.T) {
	if !strings.Contains(unitRouter, "ExecStart=/opt/lchat/lchat router") {
		t.Error("router unit missing its ExecStart line")
	}
	if !strings.Contains(unitInstance, "EnvironmentFile=-/data/%i.env") {
		t.Error("instance unit missing EnvironmentFile directive")
	}
	// Execs the per-instance live symlink (versioned deploys), not one shared binary.
	if !strings.Contains(unitInstance, "ExecStart=/opt/lchat/live/%i --socket /run/lchat/%i.sock --db /data/%i.db") {
		t.Error("instance unit missing its versioned ExecStart line")
	}
	// The bot execs the SAME per-instance live symlink as its instance, so its
	// binary tracks the app version (deployHostVersion restarts it on a move).
	if !strings.Contains(unitBot, "ExecStart=/opt/lchat/live/%i bot run") {
		t.Error("bot unit missing its versioned `bot run` ExecStart line")
	}
	if !strings.Contains(unitBot, "EnvironmentFile=-/data/%i-bot.env") {
		t.Error("bot unit missing its EnvironmentFile")
	}
}
