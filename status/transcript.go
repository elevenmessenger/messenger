package main

// 🤖 Reading a session back as turns: prompts open, replies and commands
// folded, as the mockup's reading view has it.
//
// Registry sessions are Claude Code transcripts (.jsonl, one event per
// line), already redacted when they were published; this only chooses what
// to show and never rewrites text. Amadan sessions are its ledger entries
// (prompt, reply, tool). Long sessions show the first maxTurns turns and
// link the whole file.

import (
	"bufio"
	"bytes"
	"encoding/json"
	"strings"
)

const maxTurns = 400

type turn struct {
	Kind  string // prompt | reply | tools
	N     int    // prompt number
	Text  string
	Words int
	Tools []string
}

type sessionPageView struct {
	Row          sessionRow
	Title        string
	Turns        []turn
	Cut          bool
	WithheldText string
}

type ccBlock struct {
	Type  string          `json:"type"`
	Text  string          `json:"text"`
	Name  string          `json:"name"`
	Input json.RawMessage `json:"input"`
}

type ccLine struct {
	Type   string `json:"type"`
	IsMeta any    `json:"isMeta"`
	Origin *struct {
		Kind string `json:"kind"`
	} `json:"origin"`
	Message *struct {
		Role    string          `json:"role"`
		Content json.RawMessage `json:"content"`
	} `json:"message"`
}

func truthy(v any) bool {
	switch x := v.(type) {
	case bool:
		return x
	case string:
		return x == "True" || x == "true"
	}
	return false
}

// blocks reads a message's content, which is either a string or a list.
func blocks(raw json.RawMessage) []ccBlock {
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return []ccBlock{{Type: "text", Text: s}}
	}
	var bs []ccBlock
	_ = json.Unmarshal(raw, &bs)
	return bs
}

// isHarnessText is text Claude Code wraps around a prompt that a person did
// not type: command echoes, hook output, interruption notices.
func isHarnessText(t string) bool {
	t = strings.TrimSpace(t)
	for _, p := range []string{"<command-", "<local-command", "<system-reminder", "Caveat:", "[Request interrupted", "<task-notification", "<bash-"} {
		if strings.HasPrefix(t, p) {
			return true
		}
	}
	return t == ""
}

func toolLine(b ccBlock) string {
	var in map[string]any
	_ = json.Unmarshal(b.Input, &in)
	for _, k := range []string{"description", "command", "file_path", "pattern", "url", "prompt"} {
		if v, ok := in[k].(string); ok && v != "" {
			v = strings.SplitN(v, "\n", 2)[0]
			return b.Name + ": " + shorten(v, 120)
		}
	}
	return b.Name
}

func transcriptTurns(raw []byte, limit int) ([]turn, bool) {
	var out []turn
	prompts := 0
	sc := bufio.NewScanner(bytes.NewReader(raw))
	sc.Buffer(make([]byte, 0, 1<<20), 32<<20)
	add := func(kind, text, tool string) {
		if len(out) > 0 && kind != "prompt" && out[len(out)-1].Kind == kind {
			last := &out[len(out)-1]
			if kind == "reply" {
				last.Text += "\n\n" + text
				last.Words += len(strings.Fields(text))
			} else {
				last.Tools = append(last.Tools, tool)
			}
			return
		}
		t := turn{Kind: kind, Text: text}
		switch kind {
		case "prompt":
			prompts++
			t.N = prompts
		case "reply":
			t.Words = len(strings.Fields(text))
		case "tools":
			t.Tools = []string{tool}
		}
		out = append(out, t)
	}
	for sc.Scan() {
		if len(out) >= limit {
			return out, true
		}
		var l ccLine
		if json.Unmarshal(sc.Bytes(), &l) != nil || l.Message == nil || truthy(l.IsMeta) {
			continue
		}
		switch l.Type {
		case "user":
			if l.Origin != nil && l.Origin.Kind != "" && l.Origin.Kind != "human" {
				continue
			}
			for _, b := range blocks(l.Message.Content) {
				if b.Type == "text" && !isHarnessText(b.Text) {
					add("prompt", strings.TrimSpace(b.Text), "")
				}
			}
		case "assistant":
			for _, b := range blocks(l.Message.Content) {
				switch b.Type {
				case "text":
					if strings.TrimSpace(b.Text) != "" {
						add("reply", strings.TrimSpace(b.Text), "")
					}
				case "tool_use":
					add("tools", "", toolLine(b))
				}
			}
		}
	}
	return out, false
}

func (s *Server) amadanTurns(session string) ([]turn, bool) {
	rows, err := s.db.sql.Query(`SELECT type, text FROM amadan_entries WHERE session=? AND withheld=0 ORDER BY ts LIMIT ?`, session, maxTurns+1)
	if err != nil {
		return nil, false
	}
	defer rows.Close()
	var out []turn
	n := 0
	for rows.Next() {
		var typ, text string
		if rows.Scan(&typ, &text) != nil {
			continue
		}
		switch typ {
		case "prompt":
			n++
			out = append(out, turn{Kind: "prompt", N: n, Text: text})
		case "reply":
			out = append(out, turn{Kind: "reply", Text: text, Words: len(strings.Fields(text))})
		case "tool":
			out = append(out, turn{Kind: "tools", Tools: []string{shorten(text, 120)}})
		}
	}
	if len(out) > maxTurns {
		return out[:maxTurns], true
	}
	return out, false
}
