package bot

import (
	"fmt"
	"net"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"
)

// The provider seam (#861, docs/ai-providers.md): who runs the model is sidecar
// config, chosen by LCHAT_AI_PROVIDER. A provider with a Messages-compatible API
// needs only a table entry or a few env vars. One with a different API implements
// modelClient, translating to and from these request and response shapes, and
// newModelClient picks it.
//
// Nothing here is per space yet: one sidecar process, one provider. A space
// choosing its own provider later means the instance's bot config naming one of
// these entries (the key still living only in the sidecar), not a new shape.

// modelClient is everything the bot needs from a provider. anthropicClient, which
// speaks the Messages API, is implementation #1.
type modelClient interface {
	create(req anthRequest) (*anthResponse, error)
	createStream(req anthRequest) (*anthResponse, error)
}

const (
	EnvAIProvider          = "LCHAT_AI_PROVIDER"
	EnvAIKey               = "LCHAT_AI_KEY"
	EnvAIBaseURL           = "LCHAT_AI_BASE_URL"
	EnvAIAuth              = "LCHAT_AI_AUTH"
	EnvModel               = "LCHAT_MODEL"
	EnvClassifierModel     = "LCHAT_CLASSIFIER_MODEL"
	EnvClassifierMaxTokens = "LCHAT_CLASSIFIER_MAX_TOKENS"
	EnvAnthropicKey        = "ANTHROPIC_API_KEY"
	EnvTensorXKey          = "TENSORX_API_KEY"
	envAnthropicBaseURL    = "ANTHROPIC_BASE_URL"
	providerAnthropic      = "anthropic"
	providerTensorX        = "tensorx"
)

// How the key travels. Anthropic and TensorX both take x-api-key; many other
// Messages-compatible gateways want a bearer token instead.
const (
	authAPIKey = "x-api-key"
	authBearer = "bearer"
)

type aiProvider struct {
	name string
	// label is how Eleven names the provider when members ask who sees what.
	label string
	// keyVar is where a built-in provider's key lives, one variable per
	// provider, so both keys can sit in one env and switching provider is a
	// change to LCHAT_AI_PROVIDER alone: no key ever reaches the wrong
	// provider, mid-switch or on rollback. A custom provider uses LCHAT_AI_KEY.
	keyVar string
	base   string
	auth   string // authAPIKey or authBearer
	// The two roles a call can play. model writes replies, runs tasks and builds
	// apps; classifierModel answers the one-word "is this addressed to me?" gate,
	// so it should be the provider's fastest, cheapest model.
	model           string
	classifierModel string
	// classifierMaxTokens is the gate's budget. It is a per-provider floor in
	// practice: a model that thinks before answering needs room for that, or it
	// returns no text and the bot goes quiet in groups.
	classifierMaxTokens int
	// adaptiveThinking sends {"type":"adaptive"} on reply calls. Off where the
	// models think on their own and the parameter isn't documented.
	adaptiveThinking bool
	// servesClaudeIDs is false where a saved claude-* model can't exist, and
	// onlyClaudeIDs true where nothing else can, so a model saved on another
	// provider falls back to the default instead of failing every call.
	servesClaudeIDs bool
	onlyClaudeIDs   bool
	// models is the admin console's picker: what an admin can choose for a bot
	// on this provider. The sidecar reports it to its space (declareKind), so the
	// picker follows the provider rather than listing Claude models everywhere.
	models []ModelChoice
}

// ModelChoice is one entry in the admin picker.
type ModelChoice struct {
	ID    string `json:"id"`
	Label string `json:"label"`
}

// ModelCatalog is what a sidecar tells its space about its provider: plain
// operator config, never content or a key.
type ModelCatalog struct {
	Provider string        `json:"provider"`
	Default  string        `json:"default"`
	Models   []ModelChoice `json:"models"`
}

var aiProviders = map[string]aiProvider{
	providerAnthropic: {
		name:                providerAnthropic,
		label:               "Anthropic's Claude API",
		keyVar:              EnvAnthropicKey,
		base:                "https://api.anthropic.com",
		auth:                authAPIKey,
		model:               defaultModel,
		classifierModel:     classifierModel,
		classifierMaxTokens: 5,
		adaptiveThinking:    true,
		servesClaudeIDs:     true,
		onlyClaudeIDs:       true,
		models: []ModelChoice{
			{"claude-opus-4-8", "Opus, most capable"},
			{defaultModel, "Sonnet, balanced"},
			{classifierModel, "Haiku, fast and cheap"},
		},
	},
	// Measured 2026-11-05 (docs/ai-providers.md § TensorX). glm-5.3 was the only
	// model that reported prefix-cache reads. The classifier model is deliberate:
	// the flash models tried beside it spent a small max_tokens on thinking, even
	// with thinking disabled, and returned no text. This one answers in 2 tokens.
	providerTensorX: {
		name:                providerTensorX,
		label:               "TensorX",
		keyVar:              EnvTensorXKey,
		base:                "https://api.tensorx.ai",
		auth:                authAPIKey,
		model:               "z-ai/glm-5.3",
		classifierModel:     "deepseek/deepseek-v4-flash-0731",
		classifierMaxTokens: 16,
		models: []ModelChoice{
			{"z-ai/glm-5.3", "GLM 5.3, balanced"},
			{"deepseek/deepseek-v4-flash-0731", "DeepSeek V4 Flash, fast and cheap"},
		},
	},
}

// customClassifierMaxTokens leaves an unknown model room to think before it
// answers: this gate fails silently if it runs out of tokens first.
const customClassifierMaxTokens = 256

func envTrim(name string) string { return strings.TrimSpace(os.Getenv(name)) }

// providerFromEnv reads the provider each time rather than caching it, so config
// stays where it always has been: the sidecar's env.
func providerFromEnv() aiProvider {
	name := strings.ToLower(envTrim(EnvAIProvider))
	if name == "" {
		name = providerAnthropic
	}
	p, known := aiProviders[name]
	if !known {
		// Any other name is a custom Messages-compatible endpoint, configured by
		// env alone. ValidateAIProvider requires its base URL and model, and it
		// never falls back to Anthropic: that would send decrypted messages to a
		// provider the operator didn't choose.
		p = aiProvider{
			name: name, label: name, keyVar: EnvAIKey, auth: authAPIKey, servesClaudeIDs: true,
			model: envTrim(EnvModel), classifierMaxTokens: customClassifierMaxTokens,
		}
		p.classifierModel = p.model
	}
	if base := envTrim(EnvAIBaseURL); base != "" {
		p.base = base
	} else if base := envTrim(envAnthropicBaseURL); base != "" && name == providerAnthropic {
		p.base = base
	}
	p.base = strings.TrimRight(p.base, "/")
	if a := strings.ToLower(envTrim(EnvAIAuth)); a != "" {
		p.auth = a
	}
	if m := envTrim(EnvClassifierModel); m != "" {
		p.classifierModel = m
	}
	if n, err := strconv.Atoi(envTrim(EnvClassifierMaxTokens)); err == nil && n > 0 {
		p.classifierMaxTokens = n
	}
	return p
}

// resolveModel picks the model for a call. Saved choices (the admin console, a
// charter) predate the provider, so a Claude id on a provider without Claude
// models means "the default" rather than an error on every message.
func (p aiProvider) resolveModel(requested string) string {
	if requested == "" {
		return p.model
	}
	claude := strings.HasPrefix(strings.ToLower(requested), "claude-")
	if (!p.servesClaudeIDs && claude) || (p.onlyClaudeIDs && !claude) {
		return p.model
	}
	return requested
}

// Catalog is the configured provider's picker, for the space's admin console.
// A custom provider offers just its configured model.
func Catalog() ModelCatalog {
	p := providerFromEnv()
	def := p.resolveModel(envTrim(EnvModel))
	models := p.models
	listed := false
	for _, m := range models {
		listed = listed || m.ID == def
	}
	if !listed && def != "" {
		// LCHAT_MODEL names one the table doesn't: offer it first, so the
		// default is always pickable (and the space accepts the catalog).
		models = append([]ModelChoice{{def, def}}, models...)
	}
	return ModelCatalog{Provider: p.label, Default: def, Models: models}
}

// thinkingFor is the reply calls' thinking parameter, or nil to send none.
// Haiku 400s on adaptive thinking ("adaptive thinking is not supported on this
// model") where Sonnet/Opus accept it, so a Haiku bot sends no thinking field
// (nil marshals away via omitempty). The model id is all there is to gate on.
func (p aiProvider) thinkingFor(model string) map[string]any {
	if !p.adaptiveThinking || strings.Contains(strings.ToLower(model), "haiku") {
		return nil
	}
	return map[string]any{"type": "adaptive"}
}

// ValidateAIProvider reports a provider that can't safely be used. Decrypted
// messages and the key travel to this URL, so plain http is loopback-only.
func ValidateAIProvider() error {
	p := providerFromEnv()
	if p.base == "" {
		return fmt.Errorf("%s=%q is not a built-in provider, so it needs %s", EnvAIProvider, p.name, EnvAIBaseURL)
	}
	if p.model == "" {
		return fmt.Errorf("%s=%q is not a built-in provider, so it needs %s", EnvAIProvider, p.name, EnvModel)
	}
	if p.auth != authAPIKey && p.auth != authBearer {
		return fmt.Errorf("%s must be %q or %q", EnvAIAuth, authAPIKey, authBearer)
	}
	u, err := url.Parse(p.base)
	if err != nil || u.Hostname() == "" {
		return fmt.Errorf("the base URL for provider %q isn't a valid URL", p.name)
	}
	if u.Scheme == "https" {
		return nil
	}
	if ip := net.ParseIP(u.Hostname()); u.Scheme == "http" && (u.Hostname() == "localhost" || (ip != nil && ip.IsLoopback())) {
		return nil
	}
	return fmt.Errorf("the base URL for provider %q must use https", p.name)
}

// AIKeyFromEnv returns the configured provider's key, read only from that
// provider's own variable (keyVar): every key is its provider's alone, and is
// never sent anywhere else, even when it's the only key present. An empty key
// leaves the bot on its deterministic floor, and a non-nil error says why that's
// a misconfiguration rather than a choice. Anthropic without a key is the
// long-standing deterministic-only setup, so it isn't an error.
func AIKeyFromEnv() (string, error) {
	if err := ValidateAIProvider(); err != nil {
		return "", err
	}
	p := providerFromEnv()
	if key := envTrim(p.keyVar); key != "" || p.name == providerAnthropic {
		return key, nil
	}
	return "", fmt.Errorf("provider %q needs %s", p.name, p.keyVar)
}

// AIProviderSummary is a loggable line: names only, never the key.
func AIProviderSummary() string {
	p := providerFromEnv()
	return fmt.Sprintf("%s at %s (model %s, classifier %s)", p.name, p.base, p.resolveModel(envTrim(EnvModel)), p.classifierModel)
}

// newModelClient builds the client for the configured provider. Every provider
// so far speaks the Messages API; one that doesn't gets its own modelClient here.
func newModelClient(key string, record func(model string, u anthUsage)) modelClient {
	p := providerFromEnv()
	// Long timeout: a thinking run over a large cached system prompt can
	// legitimately take a couple of minutes.
	return &anthropicClient{
		provider: p.name, key: key, base: p.base, auth: p.auth,
		http: &http.Client{Timeout: 5 * time.Minute}, record: record,
	}
}
