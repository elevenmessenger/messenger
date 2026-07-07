package bot

// The tool lane: bots using each other as tools, without ever CHATTING to
// each other (the never-reply-to-agents wall stays — typed traffic routes
// around it, runtime.handleTyped). Three pieces:
//
//   Registry   the in-process catalog of tools vetted identities provide
//              (one sidecar hosts the whole instance's bots today, so
//              dispatch is a function call).
//   The lane   a DM between caller bot and provider bot, created at the
//              caller's birth when its charter names bot tools. Every use is
//              recorded there as an encrypted, silent tool.trace event — the
//              audit trail lives where both parties (and nobody else) can
//              read it, and membership IS the scope: no lane, no call.
//   The wire   tool.call → tool.result typed payloads, the same shapes the
//              trace records. The provider side answers real tool.call
//              events too (handleTyped), so a future split sidecar — or any
//              member's client — speaks the identical protocol; hops are
//              capped so chains can't form.

import (
	"encoding/json"
	"fmt"
	"strings"
	"sync"
	"time"

	"lchat/internal/e2ee"
)

// maxToolHops bounds call chains: an orchestrator may call a provider (1);
// providers never call onward. A tool.call arriving with more is refused.
const maxToolHops = 1

// ToolDef is one provided tool. Run must be pure-ish and fast (it executes on
// the provider's frame goroutine for wire calls): no onward tool calls, no
// model calls — deterministic capabilities only.
type ToolDef struct {
	Name        string // e.g. "changelog.recent" (namespace.verb)
	Description string
	Provider    *Session // the identity that answers for it
	Run         func(args map[string]any) (string, error)
}

// modelName is the Anthropic-safe alias ("changelog.recent" → "changelog_recent").
func (d *ToolDef) modelName() string { return strings.NewReplacer(".", "_", ":", "_").Replace(d.Name) }

// Registry is the sidecar-wide tool catalog, shared by every engine under one
// Supervisor.
type Registry struct {
	mu    sync.RWMutex
	tools map[string]*ToolDef
}

func NewRegistry() *Registry { return &Registry{tools: map[string]*ToolDef{}} }

func (rg *Registry) Register(d *ToolDef) {
	rg.mu.Lock()
	defer rg.mu.Unlock()
	rg.tools[d.Name] = d
}

func (rg *Registry) Lookup(name string) *ToolDef {
	if rg == nil {
		return nil
	}
	rg.mu.RLock()
	defer rg.mu.RUnlock()
	return rg.tools[name]
}

// LookupModelName resolves the Anthropic-safe alias back to the tool.
func (rg *Registry) LookupModelName(name string) *ToolDef {
	if rg == nil {
		return nil
	}
	rg.mu.RLock()
	defer rg.mu.RUnlock()
	for _, d := range rg.tools {
		if d.modelName() == name {
			return d
		}
	}
	return nil
}

// providedBy lists the tools a given identity answers for (the engine's wire
// handler needs its own subset).
func (rg *Registry) providedBy(name string) map[string]*ToolDef {
	if rg == nil {
		return nil
	}
	rg.mu.RLock()
	defer rg.mu.RUnlock()
	out := map[string]*ToolDef{}
	for _, d := range rg.tools {
		if d.Provider != nil && d.Provider.Name == name {
			out[d.Name] = d
		}
	}
	return out
}

// botToolName extracts the registry name from a charter tools entry
// ("bot:changelog.recent" → "changelog.recent", true).
func botToolName(entry string) (string, bool) {
	if strings.HasPrefix(entry, "bot:") && len(entry) > 4 {
		return entry[4:], true
	}
	return "", false
}

// runBotTool executes one registry tool for a task run: dispatch in-process,
// then record the use in the lane thread as a silent tool.trace — the call
// happens once, the record is permanent, and the model just sees the result.
func (r *Runtime) runBotTool(def *ToolDef, args map[string]any) string {
	// A builder demo (preview.go): the bot-under-design has no lane yet, and a
	// dry run leaves no trace — nothing real happened.
	if r.dryRun {
		data, err := def.Run(args)
		if err != nil {
			return "tool failed: " + err.Error()
		}
		return data
	}
	data, err := def.Run(args)
	ok := err == nil
	result := data
	if err != nil {
		result = "tool failed: " + err.Error()
	}
	trace := map[string]any{
		"type": "tool.trace", "rid": newRID(), "tool": def.Name,
		"args": marshalArgs(args), "ok": ok, "ts": time.Now().UnixMilli(),
	}
	if ok {
		trace["data"] = truncateForTrace(data)
	} else {
		trace["error"] = err.Error()
	}
	if laneID, laneKey, found := r.laneFor(def.Provider); found {
		if e := r.sendPayloadSilent(laneID, laneKey, trace); e != nil {
			r.logf("tool lane: trace: %v", e)
		}
	} else {
		// No lane = no call: the audit property is part of the capability.
		return "tool unavailable: no lane thread with " + def.Provider.Name
	}
	return result
}

// laneFor finds the DM this bot shares with a provider identity.
func (r *Runtime) laneFor(provider *Session) (string, []byte, bool) {
	if provider == nil {
		return "", nil, false
	}
	var rl struct {
		Roster []struct {
			UserID string `json:"user_id"`
			Label  string `json:"label"`
		} `json:"roster"`
	}
	if err := r.get("/api/roster", &rl); err != nil {
		return "", nil, false
	}
	var providerUID string
	for _, e := range rl.Roster {
		if e.Label == provider.Name {
			providerUID = e.UserID
		}
	}
	if providerUID == "" {
		return "", nil, false
	}
	for id, e := range r.keys {
		if e.kind == "dm" && len(e.members) == 2 {
			for _, m := range e.members {
				if m == providerUID {
					return id, e.key, true
				}
			}
		}
	}
	return "", nil, false
}

// handleToolCall is the provider side of the wire: a genuine tool.call event
// in a thread this bot is in (today: a member's client or a test; tomorrow: a
// caller bot on another box). Answers with tool.result, silent, in place.
func (r *Runtime) handleToolCall(threadID string, key []byte, blob string) {
	var call struct {
		RID  string         `json:"rid"`
		Tool string         `json:"tool"`
		Args map[string]any `json:"args"`
		Hops int            `json:"hops"`
	}
	if e2ee.DecryptJSON(key, blob, &call) != nil || call.RID == "" {
		return
	}
	reply := map[string]any{"type": "tool.result", "rid": call.RID, "ts": time.Now().UnixMilli()}
	def := r.provides[call.Tool]
	switch {
	case def == nil:
		return // not our tool (or not a provider at all) — someone else's call
	case call.Hops > maxToolHops:
		reply["ok"] = false
		reply["error"] = "hop limit exceeded"
	default:
		data, err := def.Run(call.Args)
		if err != nil {
			reply["ok"] = false
			reply["error"] = err.Error()
		} else {
			reply["ok"] = true
			reply["data"] = truncateForTrace(data)
		}
	}
	if err := r.sendPayloadSilent(threadID, key, reply); err != nil {
		r.logf("tool lane: result: %v", err)
	}
}

// truncateForTrace bounds what lands in the log (the blob cap is 64K; traces
// should stay far below it).
func truncateForTrace(s string) string {
	const max = 8 * 1024
	if len(s) > max {
		return s[:max] + "\n[truncated]"
	}
	return s
}

func newRID() string {
	return fmt.Sprintf("t%d", time.Now().UnixNano())
}

// ChangelogTool is the first real provided tool: what shipped recently on
// this instance, straight from the embedded changelog — deterministic, no
// model, no key. Registered for the vetted identities by the Supervisor.
func ChangelogTool(base string, provider *Session) *ToolDef {
	client := newJSONClient(base)
	return &ToolDef{
		Name:        "changelog.recent",
		Description: "The most recent release notes for this space (what shipped lately).",
		Provider:    provider,
		Run: func(args map[string]any) (string, error) {
			var cl struct {
				Entries []struct {
					ID   string `json:"id"`
					Text string `json:"text"`
				} `json:"entries"`
			}
			if err := client.get("/api/changelog?token="+provider.Token, &cl); err != nil {
				return "", err
			}
			n := len(cl.Entries)
			if n > 5 {
				cl.Entries = cl.Entries[n-5:]
			}
			var b strings.Builder
			for _, e := range cl.Entries {
				b.WriteString("• ")
				b.WriteString(e.Text)
				b.WriteString("\n")
			}
			if b.Len() == 0 {
				return "no release notes yet", nil
			}
			return b.String(), nil
		},
	}
}

// marshalArgs keeps trace args JSON-safe (a defensive copy).
func marshalArgs(args map[string]any) map[string]any {
	raw, err := json.Marshal(args)
	if err != nil {
		return map[string]any{}
	}
	var out map[string]any
	if json.Unmarshal(raw, &out) != nil {
		return map[string]any{}
	}
	return out
}
