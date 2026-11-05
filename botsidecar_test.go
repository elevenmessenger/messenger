package main

import "testing"

func TestCarlosSidecarDefaults(t *testing.T) {
	env := map[string]string{
		"CARLOS_SIDECAR_HOST":       "x9-k.eleven-bots.bdr.sidecar.internal",
		"LCHAT_SPACE_DOMAIN":        "11ch.at",
		"LCHAT_INVITE_X9_K":         "claude-invite",
		"LCHAT_ELEVEN_INVITE_X9_K":  "eleven-invite",
		"LCHAT_ELEVEN_INVITE_OTHER": "not-mine",
	}
	c, ok := carlosSidecarDefaults(func(k string) string { return env[k] })
	if !ok {
		t.Fatal("a CARLOS sidecar with a space domain was not recognised")
	}
	want := carlosSidecarConfig{
		base:          "https://x9-k.11ch.at",
		claudeSession: "/data/x9-k.eleven-bots.bdr.sidecar.internal.db#Claude",
		elevenSes:     "/data/x9-k.eleven-bots.bdr.sidecar.internal.db#Eleven",
		claudeInvite:  "claude-invite",
		elevenInv:     "eleven-invite",
	}
	if c != want {
		t.Fatalf("got %+v\nwant %+v", c, want)
	}
	// Not a sidecar, or no space domain: the plain env contract applies.
	for _, e := range []map[string]string{
		{"LCHAT_SPACE_DOMAIN": "11ch.at"},
		{"CARLOS_SIDECAR_HOST": "x9-k.eleven-bots.bdr.sidecar.internal"},
		{"CARLOS_SIDECAR_HOST": "x9-k.example.com", "LCHAT_SPACE_DOMAIN": "11ch.at"},
	} {
		if _, ok := carlosSidecarDefaults(func(k string) string { return e[k] }); ok {
			t.Errorf("recognised %v as a CARLOS sidecar", e)
		}
	}
}
