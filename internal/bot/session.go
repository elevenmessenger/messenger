// Package bot is the Go bot sidecar (docs/bots.md § Direction: a Go sidecar) —
// a headless lchat member, being ported from agent/ so bots need no Node
// runtime. It runs as its own process, never inside the server: the session
// file below holds a private key that decrypts the bot's threads, and the
// server must never be able to read it (CLAUDE.md, the one rule).
package bot

import (
	"encoding/json"
	"fmt"
	"os"
)

// Session is the bot's identity: its device token and ECDH keypair. The JSON
// shape is exactly the Node sidecar's session.json (agent/config.mjs), so the
// Go bot can take over an existing bot's session file in place — same identity,
// same keys, no re-provisioning.
type Session struct {
	Token    string `json:"token"`
	Name     string `json:"name"`
	UserPub  string `json:"userPub"`
	UserPriv string `json:"userPriv"`
	// Owner marks a member-made bot (factory.go): the user id of the person it
	// belongs to. Empty for operator-provisioned identities (the trio). The
	// Node sidecar ignores unknown fields, so the file stays interchangeable.
	Owner string `json:"owner,omitempty"`
}

// LoadSession reads a session file. A missing file returns (nil, nil) — "not
// provisioned yet" is a normal state, not an error.
func LoadSession(path string) (*Session, error) {
	raw, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var s Session
	if err := json.Unmarshal(raw, &s); err != nil {
		return nil, fmt.Errorf("bot: bad session file %s: %w", path, err)
	}
	if s.Token == "" || s.UserPriv == "" {
		return nil, fmt.Errorf("bot: session file %s is missing token or key", path)
	}
	return &s, nil
}

// Save persists the session. 0600: the file is the bot's private key.
func (s *Session) Save(path string) error {
	raw, err := json.MarshalIndent(s, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(path, append(raw, '\n'), 0o600)
}
