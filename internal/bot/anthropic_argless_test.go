package bot

import (
	"encoding/json"
	"strings"
	"testing"
)

// TestAnthBlockMarshalArglessToolUse pins the echo wire shape: a tool_use the
// model called with NO arguments must round-trip with an explicit empty
// input (the API 400s without it — "tool_use.input: Field required"), while
// other block shapes never grow an input field.
func TestAnthBlockMarshalArglessToolUse(t *testing.T) {
	argless, err := json.Marshal(anthBlock{Type: "tool_use", ID: "tu_1", Name: "issues.list"})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(argless), `"input":{}`) {
		t.Fatalf("argless tool_use must carry an explicit empty input: %s", argless)
	}

	withArgs, _ := json.Marshal(anthBlock{Type: "tool_use", ID: "tu_2", Name: "fetch",
		Input: map[string]any{"url": "https://a.com/"}})
	if !strings.Contains(string(withArgs), `"url":"https://a.com/"`) {
		t.Fatalf("tool args lost: %s", withArgs)
	}

	for _, b := range []anthBlock{
		{Type: "text", Text: "hi"},
		{Type: "thinking", Thinking: "hmm", Signature: "sig"},
		{Type: "tool_result", ToolUseID: "tu_1", Content: "ok"},
	} {
		out, _ := json.Marshal(b)
		if strings.Contains(string(out), `"input"`) {
			t.Fatalf("%s block grew an input field: %s", b.Type, out)
		}
	}
}
