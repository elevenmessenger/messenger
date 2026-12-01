package bot

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func clearAIEnv(t *testing.T) {
	t.Helper()
	for _, name := range []string{
		EnvAIProvider, EnvAIKey, EnvAIBaseURL, EnvModel, EnvClassifierModel,
		EnvClassifierMaxTokens, EnvAnthropicKey, envAnthropicBaseURL, EnvAIAuth, EnvTensorXKey,
	} {
		t.Setenv(name, "")
	}
}

func TestProviderDefaultsToAnthropicUnchanged(t *testing.T) {
	clearAIEnv(t)
	t.Setenv(EnvAnthropicKey, "sk-ant")
	p := providerFromEnv()
	if p.base != "https://api.anthropic.com" || p.model != defaultModel ||
		p.classifierModel != classifierModel || p.classifierMaxTokens != 5 {
		t.Fatalf("existing sidecars must behave as before, got %+v", p)
	}
	if key, err := AIKeyFromEnv(); err != nil || key != "sk-ant" {
		t.Fatalf("AIKeyFromEnv = %q, %v", key, err)
	}
}

func TestAnthropicBaseURLStillWorksButOnlyForAnthropic(t *testing.T) {
	clearAIEnv(t)
	t.Setenv(envAnthropicBaseURL, "https://proxy.example/")
	if got := providerFromEnv().base; got != "https://proxy.example" {
		t.Fatalf("anthropic base = %q", got)
	}
	t.Setenv(EnvAIProvider, "tensorx")
	if got := providerFromEnv().base; got != "https://api.tensorx.ai" {
		t.Fatalf("tensorx must ignore ANTHROPIC_BASE_URL, base = %q", got)
	}
}

// The key that matters most: a key reaches only its own provider. Both keys
// can sit in one env, so a switch (and its rollback) is LCHAT_AI_PROVIDER alone.
func TestEachKeyGoesOnlyToItsOwnProvider(t *testing.T) {
	clearAIEnv(t)
	t.Setenv(EnvAIProvider, "tensorx")
	t.Setenv(EnvAnthropicKey, "sk-ant-secret")
	t.Setenv(EnvAIKey, "generic-secret")
	key, err := AIKeyFromEnv()
	if key != "" {
		t.Fatal("another provider's key was offered to TensorX")
	}
	if err == nil || !strings.Contains(err.Error(), EnvTensorXKey) || strings.Contains(err.Error(), "secret") {
		t.Fatalf("want an error naming %s without any key, got %v", EnvTensorXKey, err)
	}
	t.Setenv(EnvTensorXKey, "tx-key")
	if key, err := AIKeyFromEnv(); err != nil || key != "tx-key" {
		t.Fatalf("AIKeyFromEnv = %q, %v", key, err)
	}
	// Rollback: the same env, provider flipped back.
	t.Setenv(EnvAIProvider, "anthropic")
	if key, err := AIKeyFromEnv(); err != nil || key != "sk-ant-secret" {
		t.Fatalf("after rollback AIKeyFromEnv = %q, %v", key, err)
	}
	// Anthropic without its own key stays deterministic-only, whatever else is set.
	t.Setenv(EnvAnthropicKey, "")
	if key, err := AIKeyFromEnv(); err != nil || key != "" {
		t.Fatalf("anthropic took another key: %q, %v", key, err)
	}
}

func TestResolveModel(t *testing.T) {
	clearAIEnv(t)
	anthropic := providerFromEnv()
	t.Setenv(EnvAIProvider, "tensorx")
	tensorx := providerFromEnv()
	t.Setenv(EnvAIProvider, "acme")
	t.Setenv(EnvModel, "acme-1")
	custom := providerFromEnv()

	for _, tc := range []struct {
		name, requested, want string
		p                     aiProvider
	}{
		{"anthropic default", "", defaultModel, anthropic},
		{"anthropic keeps a saved model", "claude-opus-4-8", "claude-opus-4-8", anthropic},
		{"anthropic replaces a model saved on TensorX", "z-ai/glm-5.3", defaultModel, anthropic},
		{"tensorx default", "", "z-ai/glm-5.3", tensorx},
		{"tensorx replaces a saved Claude id", "claude-opus-4-8", "z-ai/glm-5.3", tensorx},
		{"tensorx replaces any casing", "Claude-Sonnet-5", "z-ai/glm-5.3", tensorx},
		{"tensorx keeps its own model", "moonshotai/kimi-k3", "moonshotai/kimi-k3", tensorx},
		{"custom may proxy Claude", "claude-sonnet-5", "claude-sonnet-5", custom},
		{"custom default", "", "acme-1", custom},
	} {
		if got := tc.p.resolveModel(tc.requested); got != tc.want {
			t.Errorf("%s: got %q, want %q", tc.name, got, tc.want)
		}
	}
}

func TestValidateAIProvider(t *testing.T) {
	for _, tc := range []struct {
		name, provider, base, model, auth, wantErr string
	}{
		{name: "anthropic default"},
		{name: "tensorx", provider: "tensorx"},
		{name: "custom needs a base", provider: "acme", model: "m", wantErr: EnvAIBaseURL},
		{name: "custom needs a model", provider: "acme", base: "https://acme.example", wantErr: EnvModel},
		{name: "custom complete", provider: "acme", base: "https://acme.example", model: "m"},
		{name: "plain http refused", provider: "acme", base: "http://acme.example", model: "m", wantErr: "https"},
		{name: "unknown scheme refused", provider: "acme", base: "ftp://acme.example", model: "m", wantErr: "https"},
		{name: "loopback http allowed", provider: "acme", base: "http://127.0.0.1:8000", model: "m"},
		{name: "localhost http allowed", provider: "acme", base: "http://localhost:8000", model: "m"},
		{name: "look-alike host refused", provider: "acme", base: "http://localhost.evil.example", model: "m", wantErr: "https"},
		{name: "override applies to built-ins", provider: "tensorx", base: "http://acme.example", wantErr: "https"},
		{name: "bearer auth", provider: "acme", base: "https://acme.example", model: "m", auth: "bearer"},
		{name: "unknown auth refused", provider: "acme", base: "https://acme.example", model: "m", auth: "basic", wantErr: EnvAIAuth},
	} {
		t.Run(tc.name, func(t *testing.T) {
			clearAIEnv(t)
			t.Setenv(EnvAIProvider, tc.provider)
			t.Setenv(EnvAIBaseURL, tc.base)
			t.Setenv(EnvModel, tc.model)
			t.Setenv(EnvAIAuth, tc.auth)
			err := ValidateAIProvider()
			if tc.wantErr == "" && err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if tc.wantErr != "" && (err == nil || !strings.Contains(err.Error(), tc.wantErr)) {
				t.Fatalf("want an error containing %q, got %v", tc.wantErr, err)
			}
		})
	}
}

func TestCustomProviderUsesTheGenericKey(t *testing.T) {
	clearAIEnv(t)
	t.Setenv(EnvAIProvider, "acme")
	t.Setenv(EnvAIBaseURL, "https://acme.example")
	t.Setenv(EnvModel, "acme-1")
	t.Setenv(EnvAnthropicKey, "sk-ant-secret")
	if key, err := AIKeyFromEnv(); key != "" || err == nil || !strings.Contains(err.Error(), EnvAIKey) {
		t.Fatalf("custom provider without %s: %q, %v", EnvAIKey, key, err)
	}
	t.Setenv(EnvAIKey, "acme-key")
	if key, err := AIKeyFromEnv(); err != nil || key != "acme-key" {
		t.Fatalf("AIKeyFromEnv = %q, %v", key, err)
	}
}

func TestInvalidProviderLeavesTheBotWithoutAKey(t *testing.T) {
	clearAIEnv(t)
	t.Setenv(EnvAIProvider, "acme")
	t.Setenv(EnvAIKey, "secret")
	if key, err := AIKeyFromEnv(); key != "" || err == nil {
		t.Fatalf("an unusable provider must not get the key: %q, %v", key, err)
	}
}

func TestSummaryNamesTheProviderButNeverTheKey(t *testing.T) {
	clearAIEnv(t)
	t.Setenv(EnvAIProvider, "tensorx")
	t.Setenv(EnvAIKey, "tx-secret")
	t.Setenv(EnvAnthropicKey, "sk-ant-secret")
	if s := AIProviderSummary(); strings.Contains(s, "secret") || !strings.Contains(s, "tensorx") {
		t.Fatalf("summary = %q", s)
	}
}

// The client reaches the configured provider, with its key and error label.
func TestClientUsesConfiguredProvider(t *testing.T) {
	clearAIEnv(t)
	var gotKey, gotPath string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotKey, gotPath = r.Header.Get("x-api-key"), r.URL.Path
		w.WriteHeader(http.StatusUnauthorized)
		io.WriteString(w, `{"error":"nope"}`)
	}))
	defer srv.Close()
	t.Setenv(EnvAIProvider, "tensorx")
	t.Setenv(EnvAIBaseURL, srv.URL)

	_, err := newAnthropicClient("tx-key", nil).create(anthRequest{Model: "m", MaxTokens: 1})
	if gotKey != "tx-key" || gotPath != "/v1/messages" {
		t.Fatalf("key %q, path %q", gotKey, gotPath)
	}
	if err == nil || !strings.HasPrefix(err.Error(), "tensorx: 401") {
		t.Fatalf("error should name the provider, got %v", err)
	}
}

// fakeClassifier records the request and answers with the given content.
func fakeClassifier(t *testing.T, content []anthBlock, stop string) (*anthropicClient, *anthRequest) {
	t.Helper()
	var got anthRequest
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if err := json.NewDecoder(r.Body).Decode(&got); err != nil {
			t.Error(err)
		}
		json.NewEncoder(w).Encode(anthResponse{Content: content, StopReason: stop})
	}))
	t.Cleanup(srv.Close)
	return &anthropicClient{key: "k", base: srv.URL, http: srv.Client()}, &got
}

func TestClassifierUsesTheProvidersModelAndBudget(t *testing.T) {
	clearAIEnv(t)
	t.Setenv(EnvAIProvider, "tensorx")
	c, got := fakeClassifier(t, []anthBlock{{Type: "text", Text: "yes"}}, "end_turn")
	r := &Runtime{Session: &Session{Name: "Eleven"}, ai: c, Logf: t.Logf}
	if !r.classifyAddressed([]string{"Sam: Eleven, help"}) {
		t.Fatal("a yes should count as addressed")
	}
	if got.Model != "deepseek/deepseek-v4-flash-0731" || got.MaxTokens != 16 {
		t.Fatalf("model %q, max_tokens %d", got.Model, got.MaxTokens)
	}
	if got.Thinking != nil {
		t.Fatalf("the classifier shouldn't ask for thinking: %v", got.Thinking)
	}
}

// Spending the whole budget on thinking used to be silent: Eleven just stopped
// answering group mentions by name, with nothing in the logs.
func TestClassifierLogsWhenTheModelGivesNoAnswer(t *testing.T) {
	clearAIEnv(t)
	c, _ := fakeClassifier(t, []anthBlock{{Type: "thinking", Thinking: "hmm"}}, "max_tokens")
	var logged []string
	r := &Runtime{Session: &Session{Name: "Eleven"}, ai: c, Logf: func(f string, a ...any) { logged = append(logged, f) }}
	if r.classifyAddressed([]string{"Sam: Eleven, help"}) {
		t.Fatal("no answer must not count as addressed")
	}
	if len(logged) != 1 || !strings.Contains(logged[0], "no answer") {
		t.Fatalf("want one log line about the missing answer, got %v", logged)
	}
}

func TestConfiguredProviderReachesAllModelCalls(t *testing.T) {
	clearAIEnv(t)
	t.Setenv(EnvAIProvider, "tensorx")
	c, got := fakeClassifier(t, []anthBlock{{Type: "text", Text: "done"}}, "end_turn")
	r := &Runtime{Session: &Session{Name: "Eleven"}, ai: c, Logf: t.Logf}
	// A charter saved while the space was on Claude.
	if _, _, err := r.execTaskOnce("persona", &TaskSpec{Model: "claude-opus-4-8", Prompt: "go"}, false); err != nil {
		t.Fatal(err)
	}
	if got.Model != "z-ai/glm-5.3" {
		t.Fatalf("a saved Claude model reached TensorX: %q", got.Model)
	}
}

// fakeProvider is a Messages endpoint that records what reached it.
type fakeCall struct {
	path, apiKey, bearer string
	req                  anthRequest
}

func fakeProvider(t *testing.T) (string, *fakeCall) {
	t.Helper()
	got := &fakeCall{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		got.path, got.apiKey, got.bearer = r.URL.Path, r.Header.Get("x-api-key"), r.Header.Get("Authorization")
		if err := json.NewDecoder(r.Body).Decode(&got.req); err != nil {
			t.Error(err)
		}
		json.NewEncoder(w).Encode(anthResponse{Content: []anthBlock{{Type: "text", Text: "hi"}}, StopReason: "end_turn"})
	}))
	t.Cleanup(srv.Close)
	return srv.URL, got
}

// The same reply call, through each built-in provider: where it goes, how the key
// travels, which model and thinking parameter it carries.
func TestReplyCallPerProvider(t *testing.T) {
	for _, tc := range []struct {
		provider, saved, wantModel string
		wantThinking               bool
	}{
		{"", "", defaultModel, true},
		{"anthropic", "claude-opus-4-8", "claude-opus-4-8", true},
		{"anthropic", "claude-haiku-4-5", "claude-haiku-4-5", false},
		{"tensorx", "", "z-ai/glm-5.3", false},
		{"tensorx", "claude-opus-4-8", "z-ai/glm-5.3", false},
	} {
		t.Run(tc.provider+"/"+tc.saved, func(t *testing.T) {
			clearAIEnv(t)
			base, got := fakeProvider(t)
			t.Setenv(EnvAIProvider, tc.provider)
			t.Setenv(EnvAIBaseURL, base)
			t.Setenv(EnvAnthropicKey, "the-key")
			t.Setenv(EnvTensorXKey, "the-key")
			key, err := AIKeyFromEnv()
			if err != nil {
				t.Fatal(err)
			}
			model := providerFromEnv().resolveModel(tc.saved)
			if _, err := newModelClient(key, nil).create(anthRequest{
				Model: model, MaxTokens: 10, Thinking: adaptiveThinking(model),
				Messages: []anthMessage{{Role: "user", Content: "hello"}},
			}); err != nil {
				t.Fatal(err)
			}
			if got.path != "/v1/messages" || got.apiKey != "the-key" || got.bearer != "" {
				t.Fatalf("path %q, x-api-key set %v, bearer %q", got.path, got.apiKey != "", got.bearer)
			}
			if got.req.Model != tc.wantModel {
				t.Fatalf("model %q, want %q", got.req.Model, tc.wantModel)
			}
			if (got.req.Thinking != nil) != tc.wantThinking {
				t.Fatalf("thinking %v, want sent=%v", got.req.Thinking, tc.wantThinking)
			}
		})
	}
}

func TestBearerAuthForACustomProvider(t *testing.T) {
	clearAIEnv(t)
	base, got := fakeProvider(t)
	t.Setenv(EnvAIProvider, "acme")
	t.Setenv(EnvAIBaseURL, base)
	t.Setenv(EnvModel, "acme-1")
	t.Setenv(EnvAIAuth, "bearer")
	t.Setenv(EnvAIKey, "the-key")
	key, err := AIKeyFromEnv()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := newModelClient(key, nil).create(anthRequest{Model: "acme-1", MaxTokens: 10}); err != nil {
		t.Fatal(err)
	}
	if got.bearer != "Bearer the-key" || got.apiKey != "" {
		t.Fatalf("want the key as a bearer token only, got x-api-key set %v, bearer set %v", got.apiKey != "", got.bearer != "")
	}
}

// The admin picker's catalog follows the provider, and every default it offers
// is one of its own models.
func TestCatalogFollowsTheProvider(t *testing.T) {
	clearAIEnv(t)
	for _, tc := range []struct{ provider, label, def string }{
		{"", "Anthropic's Claude API", defaultModel},
		{"tensorx", "TensorX", "z-ai/glm-5.3"},
	} {
		t.Setenv(EnvAIProvider, tc.provider)
		c := Catalog()
		if c.Provider != tc.label || c.Default != tc.def {
			t.Fatalf("%q: catalog %+v", tc.provider, c)
		}
		listed := false
		for _, m := range c.Models {
			listed = listed || m.ID == c.Default
			if tc.provider == "tensorx" && strings.HasPrefix(m.ID, "claude-") {
				t.Fatalf("TensorX offers a Claude model: %s", m.ID)
			}
		}
		if !listed {
			t.Fatalf("%q: default %s isn't in its own catalog", tc.provider, c.Default)
		}
	}
	t.Setenv(EnvAIProvider, "acme")
	t.Setenv(EnvAIBaseURL, "https://acme.example")
	t.Setenv(EnvModel, "acme-1")
	if c := Catalog(); len(c.Models) != 1 || c.Models[0].ID != "acme-1" || c.Default != "acme-1" {
		t.Fatalf("custom catalog %+v", c)
	}
}
