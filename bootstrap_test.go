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
	if !strings.Contains(unitInstance, "ExecStart=/opt/lchat/lchat --socket /run/lchat/%i.sock --db /data/%i.db") {
		t.Error("instance unit missing its ExecStart line")
	}
}
