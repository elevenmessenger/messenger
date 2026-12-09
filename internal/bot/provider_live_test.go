package bot

import (
	"fmt"
	"os"
	"regexp"
	"strings"
	"testing"
	"time"
)

// A live check of the configured provider, through the real client. Unit tests
// use fakes, which can't show that a provider accepts what this client sends. It
// costs a few cents, and only runs when asked:
//
//	LCHAT_LIVE_AI_TEST=1 LCHAT_AI_PROVIDER=tensorx TENSORX_API_KEY=... \
//	  go test -count=1 -run TestLiveProvider -v ./internal/bot
//
// `./deploy/ops carloku ai probe <provider>` runs it from the operator's own
// terminal, with the key read from Bitwarden. It logs only stop reasons, block types, lengths,
// usage and timings, never model text or keys. About ten calls, well inside a
// 60-a-minute rate limit.

// keyHash matches the SHA-256 of a key, which rate-limit errors can include.
var keyHash = regexp.MustCompile(`\b[0-9a-f]{64}\b`)

// liveKey is the key under test, so an error that echoes it is redacted too.
var liveKey string

func liveError(err error) string {
	s := keyHash.ReplaceAllString(err.Error(), "[key-hash]")
	if liveKey != "" {
		s = strings.ReplaceAll(s, liveKey, "[key]")
	}
	return s
}

func blockTypes(r *anthResponse) string {
	var types []string
	for _, b := range r.Content {
		types = append(types, b.Type)
	}
	return strings.Join(types, ",")
}

func TestLiveProvider(t *testing.T) {
	if os.Getenv("LCHAT_LIVE_AI_TEST") == "" {
		t.Skip("set LCHAT_LIVE_AI_TEST=1 to call the configured provider")
	}
	key, err := AIKeyFromEnv()
	if err != nil {
		t.Fatal(err)
	}
	if key == "" {
		t.Fatal("no key for the configured provider")
	}
	liveKey = key
	t.Cleanup(func() { liveKey = "" })
	p := providerFromEnv()
	model := p.resolveModel(envTrim(EnvModel))
	t.Logf("provider %s, model %s, classifier %s", p.name, model, p.classifierModel)

	var calls []string
	client := newAnthropicClient(key, func(m string, u anthUsage) {
		calls = append(calls, fmt.Sprintf("%s in=%d out=%d cacheRead=%d", m, u.InputTokens, u.OutputTokens, u.CacheReadInputTokens))
	})
	system := []anthBlock{{Type: "text", Text: "Keep replies short.", CacheControl: &anthCache{Type: "ephemeral"}}}

	t.Run("reply", func(t *testing.T) {
		resp, err := client.create(anthRequest{
			Model: model, MaxTokens: 4096, System: system, Thinking: adaptiveThinking(model),
			Messages: []anthMessage{{Role: "user", Content: "Say hello."}},
		})
		if err != nil {
			t.Fatal(liveError(err))
		}
		t.Logf("stop=%s blocks=%s textLen=%d", resp.StopReason, blockTypes(resp), len(resp.text()))
		if strings.TrimSpace(resp.text()) == "" {
			t.Fatal("no text in the reply")
		}
	})

	// The loop that task.go and research.go run: anthBlock must echo the model's
	// content back in a shape the provider accepts, with a no-argument tool too.
	for _, tc := range []struct {
		name string
		tool anthTool
	}{
		{"tool loop", anthTool{Name: "get_weather", Description: "Get the weather for a city.", InputSchema: map[string]any{
			"type": "object", "properties": map[string]any{"city": map[string]any{"type": "string"}}, "required": []any{"city"},
		}}},
		{"no-argument tool loop", anthTool{Name: "list_items", Description: "List the items.", InputSchema: map[string]any{
			"type": "object", "properties": map[string]any{},
		}}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ask := []anthMessage{{Role: "user", Content: "Use the tool, for Dublin if it takes a city."}}
			first, err := client.create(anthRequest{
				Model: model, MaxTokens: 4096, System: system, Thinking: adaptiveThinking(model),
				Tools: []anthTool{tc.tool}, ToolChoice: map[string]any{"type": "any"}, Messages: ask,
			})
			if err != nil {
				t.Fatal(liveError(err))
			}
			t.Logf("first: stop=%s blocks=%s", first.StopReason, blockTypes(first))
			var use *anthBlock
			for i := range first.Content {
				if first.Content[i].Type == "tool_use" {
					use = &first.Content[i]
				}
			}
			if use == nil {
				t.Fatal("no tool_use block")
			}
			second, err := client.create(anthRequest{
				Model: model, MaxTokens: 4096, System: system, Thinking: adaptiveThinking(model), Tools: []anthTool{tc.tool},
				Messages: append(ask,
					anthMessage{Role: "assistant", Content: first.Content},
					anthMessage{Role: "user", Content: []anthBlock{{Type: "tool_result", ToolUseID: use.ID, Content: "11C and raining"}}}),
			})
			if err != nil {
				t.Fatal(liveError(err))
			}
			t.Logf("second: stop=%s blocks=%s textLen=%d", second.StopReason, blockTypes(second), len(second.text()))
			if strings.TrimSpace(second.text()) == "" {
				t.Fatal("no text after the tool result")
			}
		})
	}

	// The app builder's path, the only caller of createStream.
	t.Run("stream", func(t *testing.T) {
		resp, err := client.createStream(anthRequest{
			Model: model, MaxTokens: 4096, System: system, Thinking: adaptiveThinking(model),
			Messages: []anthMessage{{Role: "user", Content: "Write one sentence about the sea."}},
		})
		if err != nil {
			t.Fatal(liveError(err))
		}
		t.Logf("stop=%s blocks=%s textLen=%d", resp.StopReason, blockTypes(resp), len(resp.text()))
		if strings.TrimSpace(resp.text()) == "" {
			t.Fatal("the stream came back with no text")
		}
	})

	t.Run("classifier", func(t *testing.T) {
		r := &Runtime{Session: &Session{Name: "Eleven"}, ai: client, Logf: t.Logf}
		for _, tc := range []struct {
			text string
			want bool
		}{
			{"Sam: Eleven, can you find a good pasta recipe?", true},
			{"Sam: I told my mum about Eleven yesterday.\nAlex: did she like it?", false},
		} {
			if got := r.classifyAddressed([]string{tc.text}); got != tc.want {
				t.Errorf("%q: got %v, want %v", tc.text, got, tc.want)
			}
		}
	})

	// The replay check (docs/ai-providers.md § TensorX, unresolved): the same
	// request twice, on a prompt whose answer should differ each time. A provider
	// that stores responses and replays them answers the second in a fraction of
	// the first's time with the same bytes. This reports; it doesn't judge.
	t.Run("replay", func(t *testing.T) {
		req := anthRequest{
			Model: model, MaxTokens: 4096, System: system, Thinking: adaptiveThinking(model),
			Messages: []anthMessage{{Role: "user", Content: "Invent a random eight-letter word and a random number " +
				"between 1 and 1000000. Reply with just those two, nothing else."}},
		}
		var texts [2]string
		var usage [2]anthUsage
		var took [2]time.Duration
		for i := range texts {
			start := time.Now()
			resp, err := client.create(req)
			if err != nil {
				t.Fatal(liveError(err))
			}
			took[i], texts[i], usage[i] = time.Since(start), resp.text(), resp.Usage
		}
		t.Logf("first %v, second %v", took[0].Round(time.Millisecond), took[1].Round(time.Millisecond))
		t.Logf("replies byte-identical: %v (lengths %d, %d)", texts[0] == texts[1], len(texts[0]), len(texts[1]))
		t.Logf("usage identical: %v (first %+v, second %+v)", usage[0] == usage[1], usage[0], usage[1])
		if texts[0] == texts[1] && texts[0] != "" {
			t.Log("REPLAY SUSPECTED: identical replies to a prompt that should vary. Ask the provider before moving real spaces.")
		}
	})

	for _, c := range calls {
		t.Log(c)
	}
}
