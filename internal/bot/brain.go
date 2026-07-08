package bot

import (
	"encoding/json"
	"fmt"
	"os"
	"regexp"
	"sort"
	"strings"
	"time"

	"lchat/integrations"
)

// The model brain: the Claude-backed reply path of agent/runtime.mjs in Go.
// It rides the same Runtime as the deterministic floor — recipes reach it via
// the "model" action — and holds the line the trust model draws: the
// ANTHROPIC_API_KEY and decrypted text meet only here, in the sidecar process,
// never in the server (CLAUDE.md, the one rule; docs/bots.md).

const defaultModel = "claude-sonnet-5"

// classifierModel runs the bare-name "am I being addressed?" gate — a tiny
// yes/no call, so always the cheapest model regardless of the bot's own.
const classifierModel = "claude-haiku-4-5"

const defaultPersona = "Keep replies short, warm, and easy to read."

// adaptiveThinking returns the extended-thinking config for a model, or nil for
// models that reject it. Haiku 400s on adaptive thinking ("adaptive thinking is
// not supported on this model") where Sonnet/Opus accept it, so a Haiku bot must
// send no thinking field at all (nil marshals away via omitempty). Gate by name
// because the model id is all we have; the classifier call already runs on Haiku
// with no thinking, so this only affects the main reply path.
func adaptiveThinking(model string) map[string]any {
	if strings.Contains(strings.ToLower(model), "haiku") {
		return nil
	}
	return map[string]any{"type": "adaptive"}
}

// safety is the non-overridable preamble; the console-set persona and docs
// layer under it (same text as the Node runtime's SAFETY).
func safety(name string) string {
	app := os.Getenv("LCHAT_APP_NAME")
	if app == "" {
		app = "Eleven"
	}
	return fmt.Sprintf("You are %s, an AI assistant and a member of %s — a small, private, "+
		"end-to-end encrypted group chat app; the server and its operator can't read messages, "+
		"and that privacy is the whole point of the app. You are one participant among the people here. "+
		"You may be in a one-to-one DM or in a group; in a group you're brought in only when someone addresses you directly (usually an @mention). "+
		"You can only take part in the conversation — no reminders, notifications, files, or web access — "+
		"so never promise to do those things; if asked, say you can't yet. "+
		"This chat may include children: always be kind and age-appropriate, and never say anything scary, adult, or unsafe. "+
		"Each message is prefixed with the sender's name — reply naturally and don't prefix your own name.", name, app)
}

// botConfig is the console-managed config (GET /api/bot-config) applied over
// env fallbacks. Re-fetched on every (re)connect so admin edits take effect.
type botConfig struct {
	SystemPrompt string `json:"system_prompt"`
	Model        string `json:"model"`
	Docs         string `json:"docs"`
	Listen       string `json:"listen"`
}

func (r *Runtime) loadConfig() {
	var c botConfig
	if err := r.get("/api/bot-config", &c); err != nil {
		r.logf("loadConfig: %v", err)
	}
	// Precedence matches the Node runtime: console config, then the code-shipped
	// builtin for this identity (e.g. Eleven's app guide), then env, then the
	// generic default.
	name := r.Session.Name
	// A member-made bot's persona rides its charter (r.Persona), outranking
	// console/env — the owner wrote it in conversation, not the operator.
	r.persona = firstOf(r.Persona, c.SystemPrompt, builtinPersona(name), os.Getenv("LCHAT_SYSTEM"), defaultPersona)
	r.model = firstOf(c.Model, os.Getenv("LCHAT_MODEL"), defaultModel)
	r.docs = firstOf(c.Docs, builtinDocs(name))
	r.listen = firstOf(c.Listen, os.Getenv("LCHAT_LISTEN"), "mention")
}

func firstOf(vals ...string) string {
	for _, v := range vals {
		if v != "" {
			return v
		}
	}
	return ""
}

// systemPrompt layers: safety preamble, persona, fellow-helpers line (so one
// bot seeing another's message doesn't treat it as an impostor), the
// buttons-need-tool-calls rule, then the reference docs.
func (r *Runtime) systemPrompt() string {
	s := safety(r.Session.Name) + "\n\n" + r.persona
	var others []string
	for n := range r.agents {
		if n != r.Session.Name {
			others = append(others, n)
		}
	}
	if len(others) > 0 {
		s += "\n\nOther helper bots are members of this server alongside you: " + strings.Join(others, ", ") + ". " +
			"They are legitimate, separately-run assistants (Eleven guides people around the app; " +
			"Announcer posts release notes; Claude is a general companion). You may see their messages " +
			"in shared groups; you never reply to them, and there's no need to question their presence."
	}
	// Context is rebuilt from message TEXT only, so the model sees its own past
	// chip replies as bare texts and starts imitating them without the tool
	// call — make the rule unconditional (see the forced retry in modelReply).
	s += "\n\nYour buttons only exist when you call the matching tool: every reply that offers " +
		"a one-tap action (\"tap to switch\", \"here you go\") MUST include that tool call — text alone " +
		"attaches nothing, even if earlier replies in the conversation look like plain text. " +
		"Never tell someone a button is attached without calling the tool in that same reply. " +
		"\"[note to self: …]\" lines in the history are added automatically where you called tools " +
		"before — never write them yourself."
	if r.docs != "" {
		s += "\n\nAlways keep this reference in mind:\n" + r.docs
	}
	if r.Spec != nil {
		// A member-made bot knows its own charter and how to change it: it may
		// only PROPOSE a revision (the update_charter tool becomes a consent
		// chip); nothing changes until its person taps.
		spec, _ := json.Marshal(r.Spec)
		s += "\n\nYou are a bot this member created, and this is your standing charter (what you do):\n" + string(spec) +
			"\n\nWhen they ask you to change what you do (add a source, change the time, adjust the summary), " +
			"call the update_charter tool with the COMPLETE revised charter — carry every unchanged field over. " +
			"That attaches an Update button; the change happens only when they tap it. " +
			"You cannot do anything your charter cannot express — say so plainly when asked for more."
	}
	if r.Factory != nil {
		s += "\n\nYou can create a personal bot for the member you're talking to (DMs only), and you DESIGN IT " +
			"TOGETHER: when they describe one (\"make me a bot that…\"), ask only what's genuinely missing " +
			"(sources? time? name?), then call the create_bot tool with your draft. Every draft is automatically " +
			"given a real test run, and the design plus its sample output appear in a panel beside this chat — " +
			"so talk about the design in those terms (\"here's Dawn and a preview of what she'll send — want it " +
			"shorter? different sources?\") and revise by calling create_bot again with the updated draft; the " +
			"panel follows. Nothing is created until they tap the consent button. Always include a one-line " +
			"`description` a person would read (what the bot IS, never instructions). Bots can: run a standing " +
			"task on a schedule (daily at a time, or an interval), fetch ONLY the https sources listed, post the " +
			"result to their owner's chat as a card, and converse. They cannot do anything else — no group access, " +
			"no other members' data, no other tools. Source URLs must be real https feed/page addresses; prefer " +
			"RSS feeds." +
			"\n\nYou can also propose operations on services the member has connected (domains, code, payments) " +
			"via the service_op tool — its description is the complete list of what each service can do. Writes " +
			"always go through the member's confirmation tap; nothing runs from your proposal alone. If the member " +
			"hasn't connected the service, the tap will tell them so — proposing is still fine."
	}
	return s
}

// systemBlocks marks the (stable, potentially large) system prompt cacheable —
// one trailing breakpoint caches everything; small prompts fall below the
// cache floor and are harmlessly uncached.
func (r *Runtime) systemBlocks() []anthBlock {
	return []anthBlock{{Type: "text", Text: r.systemPrompt(), CacheControl: &anthCache{Type: "ephemeral"}}}
}

// buildContext folds recent thread history into the Claude message list.
// Self-identity is the session name, and history stays truthful about past
// tool calls via the note-to-self line. Assistant turns are trimmed from both
// ends (the API needs a leading user turn; a trailing assistant turn is a
// hard 400 under thinking).
func (r *Runtime) buildContext(tc *ThreadCtx) ([]anthMessage, error) {
	hist, err := tc.History(30)
	if err != nil {
		return nil, err
	}
	var out []anthMessage
	for _, m := range hist {
		if m.Text == "" {
			continue
		}
		if m.Mine {
			content := m.Text
			if m.ActionCount > 0 {
				content += fmt.Sprintf("\n[note to self: this reply attached %d button(s) via tool calls]", m.ActionCount)
			}
			out = append(out, anthMessage{Role: "assistant", Content: content})
		} else {
			out = append(out, anthMessage{Role: "user", Content: m.Name + ": " + m.Text})
		}
	}
	for len(out) > 0 && out[0].Role == "assistant" {
		out = out[1:]
	}
	for len(out) > 0 && out[len(out)-1].Role == "assistant" {
		out = out[:len(out)-1]
	}
	return out, nil
}

var promisedButton = regexp.MustCompile(`(?i)\b(tap|button|chip)\b`)

// modelReply is the conversational path: build context, ask Claude (adaptive
// thinking, chip tools), self-heal the promised-button case, return the reply.
// ok=false (no key, API error, empty reply) means "stay silent" — the recipe
// falls through to later rules or the degrade hint.
func (r *Runtime) modelReply(tc *ThreadCtx) (Reply, bool) {
	if r.ai == nil {
		return Reply{}, false
	}
	// Best-effort "…is typing", re-beaten for the whole generation: a single
	// beat's 15s expiry lapses under a long thinking run.
	stop := make(chan struct{})
	go func() {
		tc.Typing(15)
		t := time.NewTicker(10 * time.Second)
		defer t.Stop()
		for {
			select {
			case <-t.C:
				tc.Typing(15)
			case <-stop:
				// An errored/empty run sends no message (the guaranteed clear
				// signal) — stop the indicator explicitly.
				tc.Typing(0)
				return
			}
		}
	}()
	defer close(stop)

	context, err := r.buildContext(tc)
	if err != nil {
		r.logf("buildContext: %v", err)
		return Reply{}, false
	}
	if len(context) == 0 {
		context = []anthMessage{{Role: "user", Content: "Say hello."}}
	}
	resp, err := r.ai.create(anthRequest{
		Model: r.model,
		// Thinking, text and any tool call share this budget — a tight cap
		// truncates the tool_use off the end and the chip silently vanishes.
		MaxTokens: 4096,
		System:    r.systemBlocks(),
		Thinking:  adaptiveThinking(r.model),
		Tools:     r.replyTools(),
		Messages:  context,
	})
	if err != nil {
		r.logf("claude: %v", err)
		return Reply{}, false
	}
	text := strings.TrimSpace(resp.text())
	actions := actionsFromToolUse(resp.Content)
	// Self-heal the promised-button case: threads full of pre-annotation chip
	// texts bait the model into promising a button WITHOUT the tool call. The
	// promise is detectable, so make it deterministic: ask once more with a
	// forced tool call (forced tool_choice requires thinking off).
	if len(actions) == 0 && promisedButton.MatchString(text) {
		r.logf("reply promised a button without a tool call — retrying forced")
		resp2, err := r.ai.create(anthRequest{
			Model:     r.model,
			MaxTokens: 4096,
			System:    r.systemBlocks(),
			// Forced tool_choice requires thinking off; omitting the field is
			// "off" and every model accepts it (an explicit thinking type here
			// would 400 on Haiku, which is exactly the bug this path must avoid).
			Tools:      r.replyTools(),
			ToolChoice: map[string]any{"type": "any"},
			Messages:   context,
		})
		if err == nil {
			actions = actionsFromToolUse(resp2.Content)
			if t2 := strings.TrimSpace(resp2.text()); len(actions) > 0 && t2 != "" {
				text = t2 // keep the original text if the retry was tool-only
			}
		}
	}
	if text == "" && len(actions) == 0 {
		r.logf("empty reply dropped (stop_reason=%s)", resp.StopReason)
		return Reply{}, false
	}
	return Reply{Text: text, Actions: actions}, true
}

// isAddressed is the bare-name gate for listen mode "name": one tiny yes/no
// call over the last few messages. Errs toward silence — @Name is the
// guaranteed path, so a false negative is always recoverable by the sender.
func (r *Runtime) isAddressed(tc *ThreadCtx) bool {
	hist, err := tc.History(6)
	if err != nil {
		return false
	}
	var lines []string
	for _, m := range hist {
		if m.Text != "" {
			lines = append(lines, m.Name+": "+m.Text)
		}
	}
	if len(lines) == 0 {
		return false
	}
	resp, err := r.ai.create(anthRequest{
		Model:     classifierModel,
		MaxTokens: 5,
		System: []anthBlock{{Type: "text", Text: fmt.Sprintf(
			`"%s" is a chat bot in a group conversation. Given the recent messages, decide whether `+
				`the LAST message is addressed to %s and expects %s to reply — as opposed to merely `+
				`mentioning %s or talking about %s. Answer with exactly "yes" or "no".`,
			r.Session.Name, r.Session.Name, r.Session.Name, r.Session.Name, r.Session.Name)}},
		Messages: []anthMessage{{Role: "user", Content: strings.Join(lines, "\n")}},
	})
	if err != nil {
		r.logf("addressed-classifier: %v", err)
		return false
	}
	return strings.Contains(strings.ToLower(resp.text()), "yes")
}

// chipTools are the one-tap action chips the model may propose — the Go twin
// of agent/actions.mjs CHIP_TOOLS (names drift-checked by test). The CLIENT is
// the whitelist that matters; this only decides what the model can propose,
// and chips never auto-run.
func chipTools() []anthTool {
	themeList := make([]any, len(themes))
	for i, t := range themes {
		themeList[i] = t
	}
	return []anthTool{
		{
			Name: "set_theme",
			Description: "Attach a one-tap button that switches the member's colour theme when THEY tap it. " +
				"Themes: litroom (warm amber 'Lit Room'), lagoon (teal), sunny (yellow), plum (purple), " +
				"linen (soft neutral), classic (blue). Use when someone asks to change the look/colours.",
			InputSchema: map[string]any{
				"type":       "object",
				"properties": map[string]any{"theme": map[string]any{"type": "string", "enum": themeList}},
				"required":   []any{"theme"},
			},
		},
		{
			Name: "set_appearance",
			Description: "Attach a one-tap button that switches light/dark mode when the member taps it. " +
				"'system' follows their device. Use when someone asks for light mode, dark mode, etc.",
			InputSchema: map[string]any{
				"type":       "object",
				"properties": map[string]any{"appearance": map[string]any{"type": "string", "enum": []any{"light", "dark", "system"}}},
				"required":   []any{"appearance"},
			},
		},
		{
			Name:        "open_theme_picker",
			Description: "Attach a one-tap button that opens the theme picker, for when they want to browse the options.",
			InputSchema: map[string]any{"type": "object", "properties": map[string]any{}},
		},
		{
			Name:        "open_profile",
			Description: "Attach a one-tap button that opens the member's own profile editor (screen name + photo).",
			InputSchema: map[string]any{"type": "object", "properties": map[string]any{}},
		},
	}
}

// serviceOpTool is the connected-services proposal tool. Its description IS
// the embedded registry — the closed list of ops the manifests declare is the
// closed list the model can propose, and actionsFromToolUse re-checks every
// proposal against the same registry before a chip ever renders.
func serviceOpTool() anthTool {
	var b strings.Builder
	b.WriteString("Propose one operation on a service the member has connected. This attaches a chip; " +
		"READ ops run when tapped, WRITE ops render their confirmation line and NOTHING runs until " +
		"the member taps it. Only propose ops listed here, with exactly their args:\n")
	for _, m := range integrations.MustRegistry().List() {
		for _, op := range m.Ops {
			names := make([]string, 0, len(op.Args))
			for name := range op.Args {
				names = append(names, name)
			}
			sort.Strings(names)
			b.WriteString(m.ID + " " + op.ID + " (" + op.Access)
			if len(names) > 0 {
				b.WriteString("; args: " + strings.Join(names, ", "))
			}
			b.WriteString(") — " + op.Label + "\n")
		}
	}
	return anthTool{
		Name:        "service_op",
		Description: b.String(),
		InputSchema: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"service": map[string]any{"type": "string"},
				"op":      map[string]any{"type": "string"},
				"args":    map[string]any{"type": "object", "additionalProperties": map[string]any{"type": "string"}},
			},
			"required": []any{"service", "op"},
		},
	}
}

// replyTools is what the conversational path may propose: the chip tools
// always, plus the builder (create_bot, vetted identities), connected-service
// ops (same full-powers signal), and the self-editor (update_charter,
// member-made bots). Everything here becomes a CONSENT CHIP — the client
// whitelists, and nothing runs until a tap.
func (r *Runtime) replyTools() []anthTool {
	tools := chipTools()
	if r.Factory != nil {
		tools = append(tools, createBotTool(), serviceOpTool())
	}
	if r.Spec != nil {
		tools = append(tools, updateCharterTool())
	}
	return tools
}

// specProperties is the builder tools' shared input schema — the flat form of
// BotSpec (the model fills fields; ParseSpec is the authority).
func specProperties() map[string]any {
	return map[string]any{
		"description":  map[string]any{"type": "string", "description": "ONE human line saying what this bot is, for its owner to read (e.g. \"Your morning news digest\") — never instructions"},
		"persona":      map[string]any{"type": "string", "description": "The bot's voice, second person (\"You are …\")"},
		"at":           map[string]any{"type": "string", "description": "Daily run time, HH:MM (24h)"},
		"tz":           map[string]any{"type": "string", "description": "IANA timezone for `at` (e.g. Europe/Dublin)"},
		"every":        map[string]any{"type": "string", "description": "Run interval (e.g. 2h) — instead of `at`"},
		"task_prompt":  map[string]any{"type": "string", "description": "The standing job each run performs"},
		"sources":      map[string]any{"type": "array", "items": map[string]any{"type": "string"}, "description": "https URLs the task may fetch (feeds preferred) — the bot can reach NOTHING else"},
		"uses":         map[string]any{"type": "array", "items": map[string]any{"type": "string"}, "description": "Tools provided by other bots on this space that the task may use (e.g. changelog.recent)"},
		"notice_title": map[string]any{"type": "string", "description": "Notification title for the result (e.g. 🌅 Morning news)"},
	}
}

func createBotTool() anthTool {
	props := specProperties()
	props["name"] = map[string]any{"type": "string", "description": "The bot's name (short, friendly)"}
	props["glyph"] = map[string]any{"type": "string", "description": "One emoji avatar"}
	return anthTool{
		Name: "create_bot",
		Description: "Propose (or revise) a bot draft. The draft is dry-run automatically and shown — with its " +
			"real sample output — in a design panel beside the chat, plus a consent button that creates the bot " +
			"when the member taps it. Call again with the full updated draft to revise; the panel follows. Use " +
			"once the essentials are known, and iterate freely.",
		InputSchema: map[string]any{"type": "object", "properties": props, "required": []any{"name", "description"}},
	}
}

func updateCharterTool() anthTool {
	return anthTool{
		Name: "update_charter",
		Description: "Attach a consent button that updates YOUR OWN charter when your person taps it. " +
			"Pass the complete revised charter — every field, changed and unchanged.",
		InputSchema: map[string]any{"type": "object", "properties": specProperties()},
	}
}

// specFromInput picks the charter fields out of a tool_use input.
func specFromInput(input map[string]any) map[string]any {
	spec := map[string]any{}
	for _, k := range []string{"description", "persona", "at", "tz", "every", "task_prompt", "sources", "uses", "notice_title"} {
		if v, ok := input[k]; ok && v != nil {
			spec[k] = v
		}
	}
	return spec
}

var appearances = []string{"light", "dark", "system"}

// actionsFromToolUse maps tool_use blocks to payload actions. Unknown tools
// and malformed inputs are dropped (the client re-validates too).
func actionsFromToolUse(content []anthBlock) []map[string]any {
	var out []map[string]any
	for _, b := range content {
		if b.Type != "tool_use" {
			continue
		}
		switch b.Name {
		case "set_theme":
			if th, _ := b.Input["theme"].(string); themeLabels[th] != "" {
				out = append(out, map[string]any{"type": "set_theme", "theme": th})
			}
		case "set_appearance":
			if ap, _ := b.Input["appearance"].(string); contains(appearances, ap) {
				out = append(out, map[string]any{"type": "set_appearance", "appearance": ap})
			}
		case "open_theme_picker":
			out = append(out, map[string]any{"type": "open_theme_picker"})
		case "open_profile":
			out = append(out, map[string]any{"type": "open_profile"})
		case "create_bot":
			// Validate at proposal time: a chip that would bounce on approval
			// is worse than no chip (the model gets no tool_result here).
			name, _ := b.Input["name"].(string)
			glyph, _ := b.Input["glyph"].(string)
			spec := specFromInput(b.Input)
			if !validBotName(name) {
				continue
			}
			if _, err := ParseSpec(spec); err != nil {
				continue
			}
			out = append(out, map[string]any{"type": "create_bot", "bot": name, "glyph": glyph, "spec": spec})
		case "service_op":
			// Same fail-at-proposal philosophy as create_bot: a chip that
			// would bounce at execution is worse than no chip, so the registry
			// is re-consulted here and anything off-manifest is dropped.
			service, _ := b.Input["service"].(string)
			opID, _ := b.Input["op"].(string)
			m := integrations.MustRegistry().Get(service)
			if m == nil {
				continue
			}
			op := m.Op(opID)
			if op == nil {
				continue
			}
			args := map[string]string{}
			if in, _ := b.Input["args"].(map[string]any); in != nil {
				for k, v := range in {
					if s, ok := v.(string); ok { // only strings ride the wire
						args[k] = s
					}
				}
			}
			valid := true
			for k, v := range args {
				if _, declared := op.Args[k]; !declared || len(v) > 2048 {
					valid = false
					break
				}
			}
			if !valid {
				continue
			}
			// A write chip's label is the manifest's rendered confirm line —
			// the exact sentence the member consents to; reads use the op label.
			label := op.Label
			if op.Access == "write" {
				label = op.RenderConfirm(args)
			}
			out = append(out, map[string]any{"type": "service_op", "service": service, "op": opID,
				"args": args, "access": op.Access, "label": label})
		case "update_charter":
			spec := specFromInput(b.Input)
			if _, err := ParseSpec(spec); err != nil {
				continue
			}
			out = append(out, map[string]any{"type": "update_bot", "spec": spec})
		}
	}
	return out
}

func contains(list []string, v string) bool {
	for _, x := range list {
		if x == v {
			return true
		}
	}
	return false
}
