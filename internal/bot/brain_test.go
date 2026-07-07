package bot

import (
	"os"
	"regexp"
	"testing"
)

// TestChipToolsMatchJS pins the Go chip-tool names to agent/actions.mjs
// CHIP_TOOLS — same drift-proofing as the command floor.
func TestChipToolsMatchJS(t *testing.T) {
	raw, err := os.ReadFile("../../agent/actions.mjs")
	if err != nil {
		t.Fatal(err)
	}
	var js []string
	for _, m := range regexp.MustCompile(`name: "([a-z_]+)"`).FindAllStringSubmatch(string(raw), -1) {
		js = append(js, m[1])
	}
	tools := chipTools()
	if len(js) != len(tools) {
		t.Fatalf("actions.mjs has %d tools, Go has %d", len(js), len(tools))
	}
	for i, tool := range tools {
		if js[i] != tool.Name {
			t.Errorf("tool %d: js %q, go %q", i, js[i], tool.Name)
		}
	}
}

func TestActionsFromToolUse(t *testing.T) {
	content := []anthBlock{
		{Type: "text", Text: "Here you go."},
		{Type: "tool_use", Name: "set_theme", Input: map[string]any{"theme": "lagoon"}},
		{Type: "tool_use", Name: "set_theme", Input: map[string]any{"theme": "neon"}}, // unknown theme → dropped
		{Type: "tool_use", Name: "set_appearance", Input: map[string]any{"appearance": "dark"}},
		{Type: "tool_use", Name: "delete_everything", Input: map[string]any{}}, // unknown tool → dropped
		{Type: "tool_use", Name: "open_profile"},
	}
	got := actionsFromToolUse(content)
	if len(got) != 3 {
		t.Fatalf("got %d actions: %+v", len(got), got)
	}
	if got[0]["theme"] != "lagoon" || got[1]["appearance"] != "dark" || got[2]["type"] != "open_profile" {
		t.Fatalf("bad actions: %+v", got)
	}
}

func TestAdaptiveThinking(t *testing.T) {
	// Sonnet/Opus accept adaptive thinking.
	for _, m := range []string{"claude-sonnet-5", "claude-opus-4-8"} {
		if adaptiveThinking(m)["type"] != "adaptive" {
			t.Errorf("%s should use adaptive thinking", m)
		}
	}
	// Haiku rejects it → nil (omitted from the request).
	for _, m := range []string{"claude-haiku-4-5", "claude-haiku-4-5-20251001"} {
		if adaptiveThinking(m) != nil {
			t.Errorf("%s must send no thinking field, got %v", m, adaptiveThinking(m))
		}
	}
}
