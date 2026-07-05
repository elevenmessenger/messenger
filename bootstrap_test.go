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
	if !strings.Contains(unitBot, "ExecStart=/usr/bin/node /opt/lchat/agent/agent.mjs") {
		t.Error("bot unit missing its node ExecStart line")
	}
	if !strings.Contains(unitBot, "EnvironmentFile=-/data/%i-bot.env") {
		t.Error("bot unit missing its EnvironmentFile")
	}
}
