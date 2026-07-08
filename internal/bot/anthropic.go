package bot

import (
	"bytes"
	"encoding/json"
	"errors"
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
	Name  string         `json:"name,omitempty"`
	Input map[string]any `json:"input,omitempty"`
}

type anthCache struct {
	Type string `json:"type"` // "ephemeral"
}

type anthMessage struct {
	Role    string `json:"role"`
	Content string `json:"content"`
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

// anthHTTPError is a non-200 response — carried as an error so create's retry
// loop can tell a deterministic client error (4xx: bad request/auth) from a
// transient one (5xx/429) worth retrying.
type anthHTTPError struct {
	status int
	body   string
}

func (e *anthHTTPError) Error() string { return fmt.Sprintf("anthropic: %d: %s", e.status, e.body) }

// createAttempts is how many times create tries a request. The long build call
// (large max_tokens + thinking) is a non-streamed request that intermediaries
// sometimes cut mid-response ("unexpected EOF") — almost always transient, so a
// couple of retries makes the builder resilient without masking real failures.
const createAttempts = 3

func (c *anthropicClient) create(req anthRequest) (*anthResponse, error) {
	body, err := json.Marshal(req)
	if err != nil {
		return nil, err
	}
	var lastErr error
	for attempt := 1; attempt <= createAttempts; attempt++ {
		if attempt > 1 {
			time.Sleep(time.Duration(attempt-1) * time.Second) // 1s, 2s
		}
		resp, err := c.doRequest(body)
		if err == nil {
			return resp, nil
		}
		lastErr = err
		// Deterministic client errors (4xx other than 429) won't change on a
		// retry — fail fast. Everything else (transport drops like unexpected
		// EOF, 5xx, 429) is retried.
		var he *anthHTTPError
		if errors.As(err, &he) && he.status < 500 && he.status != http.StatusTooManyRequests {
			return nil, err
		}
	}
	return nil, lastErr
}

func (c *anthropicClient) doRequest(body []byte) (*anthResponse, error) {
	hr, err := http.NewRequest("POST", c.base+"/v1/messages", bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	hr.Header.Set("Content-Type", "application/json")
	hr.Header.Set("x-api-key", c.key)
	hr.Header.Set("anthropic-version", anthropicVersion)
	resp, err := c.http.Do(hr)
	if err != nil {
		return nil, err // transport error (DNS, TLS, connection reset/EOF before headers)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		msg, _ := io.ReadAll(io.LimitReader(resp.Body, 2048))
		return nil, &anthHTTPError{status: resp.StatusCode, body: string(msg)}
	}
	var out anthResponse
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		return nil, err // e.g. unexpected EOF: connection cut mid-response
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
