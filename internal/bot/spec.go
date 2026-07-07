package bot

// BotSpec is the builder's charter: the WHOLE of what a member-made bot may
// be, expressed in a handful of bounded fields the model (and the consent
// card) can hold. It compiles into a Recipe (spec → rules), so the fail-closed
// recipe validator remains the single capability boundary — a spec can only
// ever express what the palette already has, and "make yourself able to read
// all my groups" has no spelling.
//
// The spec — not raw rules — is what rides charter.set events in the bot's DM
// with its owner: the transcript of revisions is the audit log, the latest
// accepted spec is the bot's behaviour, and editing is just more conversation.

import (
	"encoding/json"
	"fmt"
	"strings"
)

type BotSpec struct {
	// Description is the one human line — "Your morning news digest, 08:00" —
	// used everywhere a person reads what this bot IS (the consent card, the
	// Meet message, the bot's own hello). Never the task prompt, which is
	// machinery.
	Description string `json:"description,omitempty"`
	// Persona is the bot's voice ("You are Dawn, a concise morning-news
	// assistant…"). Optional; the generic default applies without it.
	Persona string `json:"persona,omitempty"`
	// The schedule: a daily wall-clock time (At + optional TZ) or an interval
	// (Every) — exactly one, and only when TaskPrompt is set.
	At    string `json:"at,omitempty"`
	TZ    string `json:"tz,omitempty"`
	Every string `json:"every,omitempty"`
	// TaskPrompt is the standing job the schedule runs ("Fetch today's
	// headlines from each source; write a 6-10 item summary…").
	TaskPrompt string `json:"task_prompt,omitempty"`
	// Sources is the fetch allowlist (https URL prefixes). Empty = no network.
	Sources []string `json:"sources,omitempty"`
	// Uses names registry tools other bots provide ("changelog.recent") that
	// the task may call through the tool lane (toollane.go). The factory
	// verifies each exists and opens a lane DM with its provider at birth.
	Uses []string `json:"uses,omitempty"`
	// NoticeTitle heads the notification a task result raises ("🌅 Morning news").
	NoticeTitle string `json:"notice_title,omitempty"`
}

const maxSpecPersona = 2000
const maxSpecSources = 8

// ParseSpec validates a decoded charter spec (from a charter.set event or a
// builder chip payload) and returns it, fail-closed.
func ParseSpec(v any) (*BotSpec, error) {
	raw, err := json.Marshal(v)
	if err != nil {
		return nil, err
	}
	var s BotSpec
	dec := json.NewDecoder(strings.NewReader(string(raw)))
	dec.DisallowUnknownFields() // an out-of-palette idea has no spelling
	if err := dec.Decode(&s); err != nil {
		return nil, fmt.Errorf("unknown or malformed spec field: %w", err)
	}
	if _, err := s.Recipe(); err != nil {
		return nil, err
	}
	return &s, nil
}

// Recipe compiles the spec into the rules the engine runs — and, by running
// the standard validator, enforces every schedule/task bound (allowlists,
// budgets, intervals) exactly as an operator-authored recipe file would get.
func (s *BotSpec) Recipe() (*Recipe, error) {
	if len(s.Persona) > maxSpecPersona {
		return nil, fmt.Errorf("persona too long")
	}
	if len(s.Description) > 200 {
		return nil, fmt.Errorf("description too long (one line, max 200)")
	}
	if len(s.Sources) > maxSpecSources {
		return nil, fmt.Errorf("too many sources (max %d)", maxSpecSources)
	}
	if len(s.Uses) > maxSpecSources {
		return nil, fmt.Errorf("too many tools (max %d)", maxSpecSources)
	}
	var rules []Rule
	if s.TaskPrompt != "" {
		task := &TaskSpec{
			Prompt: s.TaskPrompt,
			Post:   &PostSpec{To: "dms", Card: true},
		}
		if s.NoticeTitle != "" {
			task.Post.Notice = &NoticeSpec{Title: s.NoticeTitle, Body: "Ready for you"}
		}
		if len(s.Sources) > 0 {
			task.Tools = []string{"fetch"}
			task.Fetch = &FetchSpec{Allow: s.Sources}
		}
		for _, u := range s.Uses {
			if u == "" || strings.ContainsAny(u, " \n") {
				return nil, fmt.Errorf("bad tool name %q", u)
			}
			task.Tools = append(task.Tools, "bot:"+u)
		}
		rules = append(rules, Rule{On: "schedule", At: s.At, TZ: s.TZ, Every: s.Every,
			Action: "task", Task: task})
	} else if s.At != "" || s.Every != "" || len(s.Sources) > 0 || len(s.Uses) > 0 {
		return nil, fmt.Errorf("a schedule, sources, or tools need a task_prompt")
	}
	// Every member bot converses: the command floor, then its brain.
	rules = append(rules,
		Rule{On: "message", Action: "commands"},
		Rule{On: "message", Action: "model"},
	)
	r := &Recipe{Rules: rules}
	if err := r.validate(); err != nil {
		return nil, err
	}
	return r, nil
}

// Summary is the one-line human reading of the spec — the consent card's
// body, and the bot's own "here's what I do" line. The builder-authored
// Description leads; the schedule fact follows; the task PROMPT never
// appears (it's machinery, and dumping it at a person reads like a config
// file — the screenshot bug this replaces).
func (s *BotSpec) Summary() string {
	var parts []string
	if s.Description != "" {
		parts = append(parts, strings.TrimSpace(s.Description))
	}
	if s.TaskPrompt != "" {
		when := ""
		if s.At != "" {
			when = "daily at " + s.At
			if s.TZ != "" {
				when += " (" + s.TZ + ")"
			}
		} else if s.Every != "" {
			when = "every " + s.Every
		}
		if when != "" {
			parts = append(parts, when)
		}
		if s.Description == "" {
			parts = append(parts, strings.TrimSpace(s.TaskPrompt))
		}
	} else if s.Description == "" {
		return "a conversational helper (no schedule)"
	}
	return strings.Join(parts, " · ")
}
