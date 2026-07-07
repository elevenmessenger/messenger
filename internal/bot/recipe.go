package bot

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"regexp"
	"strings"
	"time"
)

// Recipe schema v1 (docs/bot-recipes.md): a bot's behaviour as data — an
// ordered list of trigger→action rules from a bounded, admin-auditable palette
// (docs/bots.md § Governance), executed by Engine. Declarative bots need no
// code, and the palette is the capability boundary: an action the schema
// doesn't name cannot be expressed, so a recipe can never escalate a bot
// beyond what the operator can read off this file.
//
// Sibling schema, deliberately not unified: docs/conversation-scripts.md
// (client-executed onboarding flows). Recipes are sidecar-executed.
type Recipe struct {
	Rules []Rule `json:"rules"`
}

// Rule is one trigger→action pair. Rules are evaluated in order; the first
// rule whose trigger matches acts, and the rest are skipped.
type Rule struct {
	// On is the trigger: "message" (an incoming chat message), "changelog"
	// (new entries in the instance's embedded changelog — the Announcer), or
	// "schedule" (the bot's own clock — a server-delivered alarm, schedule.go).
	On string `json:"on"`

	// Message-trigger refinements. Match is who the rule listens to:
	// "trigger" (default) fires only when the bot is addressed — a DM, or a
	// group @mention; "any" fires on every message the bot can read — the
	// loud, consent-gated watcher mode (docs/bots.md § Consent). Keyword
	// (case-insensitive substring) and Regex (RE2) further gate the text;
	// both set means both must match.
	Match   string `json:"match,omitempty"`
	Keyword string `json:"keyword,omitempty"`
	Regex   string `json:"regex,omitempty"`

	// Action is what a matched rule does: "commands" (answer the deterministic
	// command floor; non-commands fall through to later rules), "reply" (post
	// Text, with {name} replaced by the sender's name), or "announce" (post
	// fresh changelog entries — changelog trigger only).
	Action string `json:"action"`
	Text   string `json:"text,omitempty"`

	// Every is the changelog poll interval (Go duration, default 5m) — or, on a
	// schedule rule, the firing interval ("2h").
	Every string `json:"every,omitempty"`

	// Schedule-trigger refinements (schedule.go): At is a daily wall-clock time
	// ("09:00") in TZ (IANA name, default UTC); Repeat is "daily" (the default
	// and, today, the only option). A schedule rule takes exactly one of At or
	// Every.
	At     string `json:"at,omitempty"`
	TZ     string `json:"tz,omitempty"`
	Repeat string `json:"repeat,omitempty"`

	// Task configures the "task" action (task.go): a bounded model run with a
	// closed tool set. Schedule rules only.
	Task *TaskSpec `json:"task,omitempty"`

	re    *regexp.Regexp
	every time.Duration
	loc   *time.Location
}

// RecipePathFor mirrors the .state.json convention: the recipe rides next to
// the session file it configures.
func RecipePathFor(sessionPath string) string { return sessionPath + ".recipe.json" }

// DefaultRecipe is a bot with no recipe file: when addressed, answer the
// command floor, and let the model take anything that isn't a command —
// exactly the Node sidecar's behaviour with and without an ANTHROPIC_API_KEY
// (the model rule falls through harmlessly when there's no key).
func DefaultRecipe() *Recipe {
	return &Recipe{Rules: []Rule{
		{On: "message", Action: "commands"},
		{On: "message", Action: "model"},
	}}
}

// DefaultRecipeFor is the built-in recipe for a named identity when no recipe
// file is present, so the standard trio deploys with zero config (mirroring
// how the Node sidecar hard-wires these three). The Announcer is write-only —
// it polls the changelog and never answers messages — so it gets an announce
// recipe (and badges BOT, since it uses no model); everyone else gets the
// conversational default. An explicit <session>.recipe.json always overrides.
func DefaultRecipeFor(name string) *Recipe {
	if name == "Announcer" {
		r := &Recipe{Rules: []Rule{{On: "changelog", Action: "announce"}}}
		_ = r.validate() // populates the default poll interval
		return r
	}
	return DefaultRecipe()
}

// usesModel reports whether any rule can produce a model-generated reply — the
// signal for the AI badge (a bot with a key but no model rule, like the
// Announcer or a template-only watcher, is deterministic and badges BOT).
func (r *Recipe) usesModel() bool {
	for _, rule := range r.Rules {
		if rule.On == "message" && rule.Action == "model" {
			return true
		}
		if rule.On == "schedule" && rule.Action == "task" {
			return true
		}
	}
	return false
}

// LoadRecipe reads and validates a recipe file. A missing file returns
// (nil, nil) — "no recipe" is a normal state (the caller falls back to
// DefaultRecipe). Anything else fails closed: a recipe that doesn't validate
// must stop the bot, never silently degrade to different behaviour.
func LoadRecipe(path string) (*Recipe, error) {
	raw, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var r Recipe
	if err := json.Unmarshal(raw, &r); err != nil {
		return nil, fmt.Errorf("bad recipe %s: %w", path, err)
	}
	if err := r.validate(); err != nil {
		return nil, fmt.Errorf("bad recipe %s: %w", path, err)
	}
	return &r, nil
}

// validate enforces the palette. Unknown triggers, actions, or fields that
// don't belong together are errors — the schema is the capability boundary,
// so nothing unrecognised may pass.
func (r *Recipe) validate() error {
	if len(r.Rules) == 0 {
		return fmt.Errorf("no rules")
	}
	changelogs := 0
	for i := range r.Rules {
		rule := &r.Rules[i]
		switch rule.On {
		case "message":
			switch rule.Match {
			case "", "trigger", "any":
			default:
				return fmt.Errorf("rule %d: unknown match %q", i, rule.Match)
			}
			switch rule.Action {
			case "commands", "model":
				if rule.Text != "" {
					return fmt.Errorf("rule %d: %s takes no text", i, rule.Action)
				}
			case "reply":
				if rule.Text == "" {
					return fmt.Errorf("rule %d: reply needs text", i)
				}
			default:
				return fmt.Errorf("rule %d: unknown message action %q", i, rule.Action)
			}
			if rule.Regex != "" {
				re, err := regexp.Compile(rule.Regex)
				if err != nil {
					return fmt.Errorf("rule %d: %w", i, err)
				}
				rule.re = re
			}
			if rule.Every != "" {
				return fmt.Errorf("rule %d: every belongs to changelog rules", i)
			}
			if rule.At != "" || rule.TZ != "" || rule.Repeat != "" || rule.Task != nil {
				return fmt.Errorf("rule %d: at/tz/repeat/task belong to schedule rules", i)
			}
		case "schedule":
			if err := validateScheduleRule(i, rule); err != nil {
				return err
			}
		case "changelog":
			changelogs++
			if changelogs > 1 {
				return fmt.Errorf("rule %d: at most one changelog rule (one announce state per bot)", i)
			}
			if rule.Action != "announce" {
				return fmt.Errorf("rule %d: unknown changelog action %q", i, rule.Action)
			}
			if rule.Match != "" || rule.Keyword != "" || rule.Regex != "" || rule.Text != "" ||
				rule.At != "" || rule.TZ != "" || rule.Repeat != "" || rule.Task != nil {
				return fmt.Errorf("rule %d: changelog rules take only every", i)
			}
			rule.every = 5 * time.Minute
			if rule.Every != "" {
				d, err := time.ParseDuration(rule.Every)
				if err != nil || d <= 0 {
					return fmt.Errorf("rule %d: bad every %q", i, rule.Every)
				}
				rule.every = d
			}
		default:
			return fmt.Errorf("rule %d: unknown trigger %q", i, rule.On)
		}
	}
	return nil
}

// Watches reports whether any rule reads beyond addressed messages — the flag
// that carries the watcher consent weight (docs/bots.md § Consent).
func (r *Recipe) Watches() bool {
	for _, rule := range r.Rules {
		if rule.On == "message" && rule.Match == "any" {
			return true
		}
	}
	return false
}

// handler folds the message rules into the Runtime's Handler seam. First
// matching rule acts. A "commands" rule that was addressed but got a
// non-command lets later rules try; if nothing else acts, an addressed
// message falls back to the no-AI hint (only without a model — with one, a
// failed model call stays silent, like the Node runtime).
func (r *Recipe) handler(botName string, aiEnabled bool) func(*ThreadCtx, Incoming) (Reply, bool) {
	strip := mentionStripper(botName)
	return func(tc *ThreadCtx, in Incoming) (Reply, bool) {
		sawCommands := false
		for _, rule := range r.Rules {
			if rule.On != "message" {
				continue
			}
			if rule.Match != "any" && !in.Triggered {
				continue
			}
			text := strip(in.Text)
			if rule.Keyword != "" && !strings.Contains(strings.ToLower(in.Text), strings.ToLower(rule.Keyword)) {
				continue
			}
			if rule.re != nil && !rule.re.MatchString(in.Text) {
				continue
			}
			switch rule.Action {
			case "commands":
				if rep, ok := RunCommand(text, aiEnabled); ok {
					return rep, true
				}
				sawCommands = true // not a command — later rules may still act
			case "reply":
				return Reply{Text: strings.ReplaceAll(rule.Text, "{name}", in.Sender)}, true
			case "model":
				if rep, ok := tc.ModelReply(); ok {
					return rep, true
				}
				// No brain, or the call failed — later rules may still act.
			}
		}
		if sawCommands && in.Triggered && !aiEnabled {
			return Reply{Text: degradeText}, true
		}
		return Reply{}, false
	}
}

// Engine runs one bot from its recipe: the live Runtime with the folded
// message rules, plus a poller per changelog rule. This is the whole of
// `lchat bot run` for one identity.
type Engine struct {
	Base        string
	Session     *Session
	SessionPath string // for the announce state file (StatePathFor)
	Recipe      *Recipe
	// AIKey is the ANTHROPIC_API_KEY (empty = deterministic-only: model rules
	// fall through, the bot badges BOT, and nothing ever leaves the box).
	AIKey string
	// Factory arms the builder (vetted identities under a Supervisor): the
	// create_bot tool + builder.approve handling (factory.go).
	Factory *Factory
	// Spec + CharterPath + Glyph configure a member-made bot: its charter is
	// its behaviour AND its brain's context, revisions arrive as charter.set
	// events in the owner DM, and Restart relaunches the engine on acceptance.
	Spec        *BotSpec
	CharterPath string
	Glyph       string
	Restart     func()
	// Tools is the sidecar-wide registry; Provides is what this identity
	// answers for on the tool lane (toollane.go).
	Tools    *Registry
	Provides []*ToolDef
	// Ready, if set, is forwarded to the Runtime (called once the bot is live).
	Ready func()
	Logf  func(format string, args ...any)
}

func (e *Engine) Run(ctx context.Context) error {
	for _, rule := range e.Recipe.Rules {
		if rule.On != "changelog" {
			continue
		}
		a := &Announcer{Base: e.Base, Session: e.Session, StatePath: StatePathFor(e.SessionPath), Logf: e.Logf}
		go a.Run(ctx, rule.every)
	}
	// Schedule rules ride the runtime's connection: on every connect the
	// scheduler reconciles pending server-side alarms, and delivered ticks
	// arrive as frames (runtime.handleTyped → onTick).
	var schedRules []*Rule
	for i := range e.Recipe.Rules {
		if e.Recipe.Rules[i].On == "schedule" {
			schedRules = append(schedRules, &e.Recipe.Rules[i])
		}
	}
	// The AI brain is live only when the recipe can actually use it: a bot with
	// a key but no model rule (the Announcer, a template-only watcher) is
	// deterministic and must badge BOT, not AI.
	aiKey := ""
	if e.Recipe.usesModel() {
		aiKey = e.AIKey
	}
	rt := &Runtime{
		Base:     e.Base,
		Session:  e.Session,
		Handler:  e.Recipe.handler(e.Session.Name, aiKey != ""),
		AIKey:    aiKey,
		Factory:  e.Factory,
		Spec:     e.Spec,
		Tools:    e.Tools,
		Provides: e.Provides,
		Ready:    e.Ready,
		Logf:     e.Logf,
	}
	if e.Spec != nil {
		rt.Persona = e.Spec.Persona
		charterPath, glyph, restart := e.CharterPath, e.Glyph, e.Restart
		rt.OnCharterSet = func(newGlyph string, spec *BotSpec) error {
			if newGlyph == "" {
				newGlyph = glyph
			}
			if err := writeCharter(charterPath,
				&charterFile{Name: e.Session.Name, Glyph: newGlyph, Spec: spec}); err != nil {
				return err
			}
			if restart != nil {
				restart()
			}
			return nil
		}
	}
	if len(schedRules) > 0 {
		sched := &scheduler{rt: rt, rules: schedRules}
		rt.onTick = sched.onTick
		prevReady := rt.Ready
		rt.Ready = func() {
			// Reconcile before signalling ready, so "the bot is live" implies
			// "its alarms are armed" (tests and supervisors rely on it).
			sched.onConnected()
			if prevReady != nil {
				prevReady()
			}
		}
	}
	return rt.Run(ctx)
}
