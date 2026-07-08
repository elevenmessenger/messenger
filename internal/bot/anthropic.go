package bot

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"time"
)

// A minimal Anthropic Messages API client — just the slice the bot brain
// needs (system blocks with cache markers, adaptive thinking, tools), on
// net/http so the static binary takes no new dependency. Base URL and key
// come from the same env the SDKs read (ANTHROPIC_API_KEY,
// ANTHROPIC_BASE_URL), so tests point it at an httptest server.

const anthropicVersion = "2023-06-01"

type anthropicClient struct {
	key  string
	base string
	http *http.Client
}

func newAnthropicClient(key string) *anthropicClient {
	base := os.Getenv("ANTHROPIC_BASE_URL")
	if base == "" {
		base = "https://api.anthropic.com"
	}
	// Long timeout: a thinking run over a large cached system prompt can
	// legitimately take a couple of minutes.
	return &anthropicClient{key: key, base: base, http: &http.Client{Timeout: 5 * time.Minute}}
}

type anthBlock struct {
	Type string `json:"type"`
	Text string `json:"text,omitempty"`
	// CacheControl marks the prefix up to this block cacheable (the big system
	// prompt rides every call — see systemBlocks in brain.go).
	CacheControl *anthCache `json:"cache_control,omitempty"`
	// tool_use response fields
	ID    string         `json:"id,omitempty"`
	Name  string         `json:"name,omitempty"`
	Input map[string]any `json:"input,omitempty"`
	// tool_result request fields (the task loop's round-trip, task.go)
	ToolUseID string `json:"tool_use_id,omitempty"`
	Content   any    `json:"content,omitempty"`
	// Extended-thinking blocks. A tool loop echoes the model's content back
	// verbatim as the assistant turn, and the API REQUIRES thinking blocks to
	// come back intact (signature and all) — dropping these fields turned
	// every live thinking+tools run into a 400 ("thinking.thinking: Field
	// required"), which the scripted test fakes could never surface.
	Thinking  string `json:"thinking,omitempty"`
	Signature string `json:"signature,omitempty"`
	Data      string `json:"data,omitempty"` // redacted_thinking payload
}

type anthCache struct {
	Type string `json:"type"` // "ephemeral"
}

// anthMessage's content is either a plain string (the conversational path) or
// a []anthBlock (the task loop's tool_use / tool_result turns).
type anthMessage struct {
	Role    string `json:"role"`
	Content any    `json:"content"`
}

type anthTool struct {
	Name        string         `json:"name"`
	Description string         `json:"description"`
	InputSchema map[string]any `json:"input_schema"`
}

type anthRequest struct {
	Model      string         `json:"model"`
	MaxTokens  int            `json:"max_tokens"`
	System     []anthBlock    `json:"system,omitempty"`
	Thinking   map[string]any `json:"thinking,omitempty"`
	Tools      []anthTool     `json:"tools,omitempty"`
	ToolChoice map[string]any `json:"tool_choice,omitempty"`
	Messages   []anthMessage  `json:"messages"`
}

type anthResponse struct {
	Content    []anthBlock `json:"content"`
	StopReason string      `json:"stop_reason"`
}

func (c *anthropicClient) create(req anthRequest) (*anthResponse, error) {
	body, err := json.Marshal(req)
	if err != nil {
		return nil, err
	}
	hr, err := http.NewRequest("POST", c.base+"/v1/messages", bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	hr.Header.Set("Content-Type", "application/json")
	hr.Header.Set("x-api-key", c.key)
	hr.Header.Set("anthropic-version", anthropicVersion)
	resp, err := c.http.Do(hr)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		msg, _ := io.ReadAll(io.LimitReader(resp.Body, 2048))
		return nil, fmt.Errorf("anthropic: %d: %s", resp.StatusCode, msg)
	}
	var out anthResponse
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		return nil, err
	}
	return &out, nil
}

// text joins the response's text blocks.
func (r *anthResponse) text() string {
	var b bytes.Buffer
	for _, blk := range r.Content {
		if blk.Type == "text" {
			b.WriteString(blk.Text)
		}
	}
	return b.String()
}
