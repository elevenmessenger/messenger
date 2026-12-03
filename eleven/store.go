package main

import (
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"lchat/internal/client"
)

// The session store: ~/.eleven holds one session file per space plus the home
// sign-in. Every file is a private key in JSON clothing, hence 0600/0700.
//
//	~/.eleven/spaces/<host>.json   one client.Session per space
//	~/.eleven/home.json            the home vault session (token + blob key)
//
// A -session flag bypasses the store entirely (single-space mode, for scripts
// pinning a specific identity file) — that path never touches this type.
type store struct {
	dir string
}

func openStore(dir string) (*store, error) {
	st := &store{dir: dir}
	if err := os.MkdirAll(filepath.Join(dir, "spaces"), 0o700); err != nil {
		return nil, err
	}
	if err := st.migrateLegacy(); err != nil {
		return nil, err
	}
	return st, nil
}

// migrateLegacy moves a pre-multi-space ~/.eleven/session.json into spaces/.
func (st *store) migrateLegacy() error {
	legacy := filepath.Join(st.dir, "session.json")
	sess, err := client.LoadSession(legacy)
	if err != nil || sess == nil {
		return err
	}
	if sess.Base == "" {
		return fmt.Errorf("%s has no server URL — re-join with `eleven join`", legacy)
	}
	if err := st.saveSpace(sess); err != nil {
		return err
	}
	if err := os.Remove(legacy); err != nil {
		return err
	}
	fmt.Fprintf(os.Stderr, "(Moved %s into %s.)\n", legacy, filepath.Join(st.dir, "spaces"))
	return nil
}

func (st *store) spacePath(sess *client.Session) (string, error) {
	u, err := url.Parse(sess.Base)
	if err != nil || u.Host == "" {
		return "", fmt.Errorf("bad space URL %q", sess.Base)
	}
	return filepath.Join(st.dir, "spaces", u.Host+".json"), nil
}

func (st *store) saveSpace(sess *client.Session) error {
	path, err := st.spacePath(sess)
	if err != nil {
		return err
	}
	// Overwriting with a copy that predates the ML-KEM seed must not drop it.
	prev, _ := client.LoadSession(path)
	return client.KeepSeed(prev, sess).Save(path)
}

// spaces loads every saved space, hosts alphabetical (stable for display and
// for "first match wins" resolution).
func (st *store) spaces() ([]*client.Session, error) {
	glob, err := filepath.Glob(filepath.Join(st.dir, "spaces", "*.json"))
	if err != nil {
		return nil, err
	}
	sort.Strings(glob)
	var out []*client.Session
	for _, p := range glob {
		sess, err := client.LoadSession(p)
		if err != nil {
			fmt.Fprintf(os.Stderr, "eleven: skipping %s: %v\n", p, err)
			continue
		}
		if sess != nil && sess.Base != "" {
			out = append(out, sess)
		}
	}
	return out, nil
}

func (st *store) homePath() string { return filepath.Join(st.dir, "home.json") }

// homeSession loads the saved home sign-in, nil when there is none.
func (st *store) homeSession() (*client.HomeSession, error) {
	raw, err := os.ReadFile(st.homePath())
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var hs client.HomeSession
	if err := json.Unmarshal(raw, &hs); err != nil {
		return nil, fmt.Errorf("bad home session file %s: %w", st.homePath(), err)
	}
	if hs.Token == "" || hs.DEK == "" {
		return nil, fmt.Errorf("home session file %s is missing its session", st.homePath())
	}
	return &hs, nil
}

func (st *store) saveHomeSession(hs *client.HomeSession) error {
	raw, err := json.MarshalIndent(hs, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(st.homePath(), append(raw, '\n'), 0o600)
}

// spaceLabel names a space for display: its vault name when the backup had
// one, else its host.
func spaceLabel(sess *client.Session) string {
	if sess.SpaceName != "" {
		return sess.SpaceName
	}
	if u, err := url.Parse(sess.Base); err == nil && u.Host != "" {
		return u.Host
	}
	return sess.Base
}

// spaceHost is the space's host, for the space/chat needle syntax.
func spaceHost(sess *client.Session) string {
	if u, err := url.Parse(sess.Base); err == nil {
		return u.Host
	}
	return sess.Base
}

func matchesSpace(sess *client.Session, needle string) bool {
	needle = strings.ToLower(needle)
	return strings.Contains(strings.ToLower(spaceHost(sess)), needle) ||
		strings.Contains(strings.ToLower(sess.SpaceName), needle)
}
