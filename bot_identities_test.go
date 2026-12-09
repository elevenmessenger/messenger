package main

import "testing"

// 🤖 The Claude bot is retired (docs/bots.md § Retired identities): a Carloku
// sidecar never derives it (a leftover invite in the bundle is ignored), a
// fresh bot is no longer named Claude by default, and env-sourced identities
// are marked stock so bot run skips a leftover Claude session by name.
func TestBotIdentitiesRetireClaude(t *testing.T) {
	env := func(m map[string]string) func(string) string { return func(k string) string { return m[k] } }

	// A Carloku sidecar with a leftover Claude invite in its bundle: Eleven only.
	sc, ok := carlosSidecarDefaults(env(map[string]string{
		"CARLOS_SIDECAR_HOST":      "x9-k.eleven-bots.bdr.sidecar.internal",
		"LCHAT_SPACE_DOMAIN":       "11ch.at",
		"LCHAT_INVITE_X9_K":        "claude-invite",
		"LCHAT_ELEVEN_INVITE_X9_K": "eleven-invite",
	}))
	if !ok {
		t.Fatal("not recognised as a sidecar")
	}
	ids := botIdentities(nil, env(nil), sc)
	if len(ids) != 1 || ids[0].name != "Eleven" || ids[0].invite != "eleven-invite" {
		t.Fatalf("sidecar identities = %+v", ids)
	}

	// A router-box env file from before the retirement: the slot still resolves
	// (bot run then skips the session by its name, Claude), marked stock.
	ids = botIdentities(nil, env(map[string]string{
		"LCHAT_SESSION": "/data/h-bot/session.json", "LCHAT_INVITE": "spent",
		"LCHAT_ELEVEN_SESSION": "/data/h-bot/eleven.json",
	}), carlosSidecarConfig{})
	if len(ids) != 2 || !ids[0].stock || !ids[1].stock || ids[1].name != "Eleven" {
		t.Fatalf("router identities = %+v", ids)
	}

	// A hand-run bot is a custom bot: it runs whatever session it's given, and a
	// fresh one is no longer named Claude by default.
	ids = botIdentities(nil, env(map[string]string{"LCHAT_INVITE": "inv"}), carlosSidecarConfig{})
	if len(ids) != 1 || ids[0].stock || ids[0].name != "Assistant" || ids[0].invite != "inv" {
		t.Fatalf("hand-run identities = %+v", ids)
	}
	ids = botIdentities([]string{"mine.json"}, env(map[string]string{"LCHAT_AGENT_NAME": "Chef"}), carlosSidecarConfig{})
	if len(ids) != 1 || ids[0].stock || ids[0].name != "Chef" {
		t.Fatalf("command-line identities = %+v", ids)
	}
}
