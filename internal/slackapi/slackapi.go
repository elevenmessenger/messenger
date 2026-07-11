// Package slackapi mirrors a Slack workspace into a Slack-export-shaped
// directory via the Web API — users.json, channels.json, one JSON file per
// channel per day — so internal/slackexport parses it exactly like the
// admin-download ZIP and the import pipeline runs unchanged.
//
// The snapshot directory is also the fetch's resume state: channels are
// marked complete as they finish, so an interrupted fetch (Slack's history
// API is rate-limited to roughly a request per second on big workspaces)
// re-runs only what it hadn't finished. Message objects are stored as the
// raw JSON Slack returned — no re-shaping between the API and the parser.
//
// Needed user-token scopes: users:read, channels:read, channels:history —
// plus files:read if file bytes are imported. Public channels only, by
// policy (docs/slack-import.md): the token may well see private channels
// and DMs; we never ask for them.
package slackapi

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// AppManifest is a Slack app manifest for the "Eleven Importer" app: paste it
// at api.slack.com/apps → Create New App → "From a manifest" and the app
// exists with exactly the scopes the importer needs — no checkbox hunting.
// It requests USER token scopes (the importer reads as the installing admin;
// a bot token would have to join every channel) and nothing else: no bot, no
// events, no webhooks — it can only read what the import needs.
const AppManifest = `{
  "display_information": {
    "name": "Eleven Importer",
    "description": "Reads this workspace's public channels so they can move to Eleven, the end-to-end encrypted messenger.",
    "background_color": "#6a3de8"
  },
  "oauth_config": {
    "scopes": {
      "user": ["users:read", "channels:read", "channels:history", "files:read"]
    }
  },
  "settings": {
    "org_deploy_enabled": false,
    "socket_mode_enabled": false,
    "token_rotation_enabled": false
  }
}`

// Client fetches one workspace with one token.
type Client struct {
	Token string
	Base  string       // API root; defaults to https://slack.com/api
	HC    *http.Client // defaults to a 60s-timeout client
	Logf  func(format string, args ...any)
}

func (c *Client) init() {
	if c.Base == "" {
		c.Base = "https://slack.com/api"
	}
	if c.HC == nil {
		c.HC = &http.Client{Timeout: 60 * time.Second}
	}
	if c.Logf == nil {
		c.Logf = func(string, ...any) {}
	}
}

// fetchState is the snapshot's resume marker: which channels are complete.
type fetchState struct {
	Team     string          `json:"team"`
	Channels map[string]bool `json:"channels"` // channel id → fully written
}

// Fetch mirrors the workspace into dir and returns the team name. Re-running
// against an existing snapshot skips completed channels; users.json and
// channels.json are refreshed every run (they're one call each and staleness
// there is worse than the cost).
func (c *Client) Fetch(dir string) (string, error) {
	c.init()

	var auth struct {
		Team string `json:"team"`
	}
	if err := c.call("auth.test", nil, &auth); err != nil {
		return "", fmt.Errorf("slackapi: token check failed: %w", err)
	}
	c.Logf("connected to the %q workspace", auth.Team)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	state := loadState(dir)
	if state.Team != "" && state.Team != auth.Team {
		return "", fmt.Errorf("slackapi: snapshot %s belongs to workspace %q, not %q — use a different --snapshot dir", dir, state.Team, auth.Team)
	}
	state.Team = auth.Team

	users, err := c.fetchUsers()
	if err != nil {
		return "", err
	}
	if err := writeJSONFile(filepath.Join(dir, "users.json"), users); err != nil {
		return "", err
	}
	c.Logf("users: %d", len(users))

	channels, err := c.fetchChannels()
	if err != nil {
		return "", err
	}
	if err := writeJSONFile(filepath.Join(dir, "channels.json"), rawSlice(channels)); err != nil {
		return "", err
	}
	c.Logf("channels: %d", len(channels))

	for _, ch := range channels {
		if state.Channels[ch.id] {
			c.Logf("#%s: already fetched", ch.name)
			continue
		}
		n, err := c.fetchChannelHistory(dir, ch)
		if err != nil {
			return "", fmt.Errorf("slackapi: #%s: %w", ch.name, err)
		}
		state.Channels[ch.id] = true
		if err := saveState(dir, state); err != nil {
			return "", err
		}
		c.Logf("#%s: %d messages", ch.name, n)
	}
	return auth.Team, nil
}

func (c *Client) fetchUsers() ([]json.RawMessage, error) {
	var users []json.RawMessage
	cursor := ""
	for {
		var out struct {
			Members []json.RawMessage `json:"members"`
		}
		params := url.Values{"limit": {"200"}}
		if cursor != "" {
			params.Set("cursor", cursor)
		}
		next, err := c.callPaged("users.list", params, &out)
		if err != nil {
			return nil, err
		}
		users = append(users, out.Members...)
		if cursor = next; cursor == "" {
			return users, nil
		}
	}
}

// channelRaw keeps Slack's channel object raw (the parser reads it as-is)
// alongside the two fields the fetcher itself needs.
type channelRaw struct {
	id   string
	name string
	raw  map[string]any
}

func rawSlice(chs []channelRaw) []map[string]any {
	out := make([]map[string]any, len(chs))
	for i, ch := range chs {
		out[i] = ch.raw
	}
	return out
}

func (c *Client) fetchChannels() ([]channelRaw, error) {
	var channels []channelRaw
	cursor := ""
	for {
		var out struct {
			Channels []map[string]any `json:"channels"`
		}
		// Public channels only (policy), archived included — years of history
		// live in archived channels.
		params := url.Values{"types": {"public_channel"}, "exclude_archived": {"false"}, "limit": {"200"}}
		if cursor != "" {
			params.Set("cursor", cursor)
		}
		next, err := c.callPaged("conversations.list", params, &out)
		if err != nil {
			return nil, err
		}
		for _, raw := range out.Channels {
			id, _ := raw["id"].(string)
			name, _ := raw["name"].(string)
			if id == "" || name == "" {
				continue
			}
			// The export format carries members inline; the API needs one
			// more call per channel.
			members, err := c.fetchMembers(id)
			if err != nil {
				return nil, fmt.Errorf("members of #%s: %w", name, err)
			}
			raw["members"] = members
			channels = append(channels, channelRaw{id: id, name: name, raw: raw})
		}
		if cursor = next; cursor == "" {
			return channels, nil
		}
	}
}

func (c *Client) fetchMembers(channelID string) ([]string, error) {
	members := []string{}
	cursor := ""
	for {
		var out struct {
			Members []string `json:"members"`
		}
		params := url.Values{"channel": {channelID}, "limit": {"200"}}
		if cursor != "" {
			params.Set("cursor", cursor)
		}
		next, err := c.callPaged("conversations.members", params, &out)
		if err != nil {
			return nil, err
		}
		members = append(members, out.Members...)
		if cursor = next; cursor == "" {
			return members, nil
		}
	}
}

// fetchChannelHistory writes one channel's full history as day files. The
// channel directory is rebuilt from scratch (a partial dir from a killed run
// must never mix with a fresh pass).
func (c *Client) fetchChannelHistory(dir string, ch channelRaw) (int, error) {
	chDir := filepath.Join(dir, ch.name)
	if err := os.RemoveAll(chDir); err != nil {
		return 0, err
	}
	if err := os.MkdirAll(chDir, 0o700); err != nil {
		return 0, err
	}

	var msgs []map[string]any
	cursor := ""
	for {
		var out struct {
			Messages []map[string]any `json:"messages"`
		}
		params := url.Values{"channel": {ch.id}, "limit": {"200"}}
		if cursor != "" {
			params.Set("cursor", cursor)
		}
		next, err := c.callPaged("conversations.history", params, &out)
		if err != nil {
			return 0, err
		}
		msgs = append(msgs, out.Messages...)
		if cursor = next; cursor == "" {
			break
		}
	}

	// history returns thread PARENTS only; replies need one call per thread.
	// (A parent's thread_ts equals its own ts.)
	var all []map[string]any
	for _, m := range msgs {
		all = append(all, m)
		ts, _ := m["ts"].(string)
		threadTS, _ := m["thread_ts"].(string)
		replyCount, _ := m["reply_count"].(float64)
		if threadTS == "" || threadTS != ts || replyCount == 0 {
			continue
		}
		replies, err := c.fetchReplies(ch.id, ts)
		if err != nil {
			return 0, err
		}
		all = append(all, replies...)
	}

	// Group by UTC day, the export's layout. The parser re-sorts by ts, so
	// per-file order doesn't matter.
	byDay := map[string][]map[string]any{}
	for _, m := range all {
		ts, _ := m["ts"].(string)
		secs, _ := strconv.ParseInt(strings.SplitN(ts, ".", 2)[0], 10, 64)
		day := time.Unix(secs, 0).UTC().Format("2006-01-02")
		byDay[day] = append(byDay[day], m)
	}
	for day, dayMsgs := range byDay {
		if err := writeJSONFile(filepath.Join(chDir, day+".json"), dayMsgs); err != nil {
			return 0, err
		}
	}
	return len(all), nil
}

func (c *Client) fetchReplies(channelID, threadTS string) ([]map[string]any, error) {
	var replies []map[string]any
	cursor := ""
	for {
		var out struct {
			Messages []map[string]any `json:"messages"`
		}
		params := url.Values{"channel": {channelID}, "ts": {threadTS}, "limit": {"200"}}
		if cursor != "" {
			params.Set("cursor", cursor)
		}
		next, err := c.callPaged("conversations.replies", params, &out)
		if err != nil {
			return nil, err
		}
		for _, m := range out.Messages {
			// replies includes the parent; history already carried it.
			if ts, _ := m["ts"].(string); ts != threadTS {
				replies = append(replies, m)
			}
		}
		if cursor = next; cursor == "" {
			return replies, nil
		}
	}
}

// call invokes one Web API method, honouring 429 Retry-After.
func (c *Client) call(method string, params url.Values, out any) error {
	_, err := c.callPaged(method, params, out)
	return err
}

// callPaged is call, also returning response_metadata.next_cursor.
func (c *Client) callPaged(method string, params url.Values, out any) (string, error) {
	if params == nil {
		params = url.Values{}
	}
	for attempt := 0; ; attempt++ {
		req, err := http.NewRequest("GET", c.Base+"/"+method+"?"+params.Encode(), nil)
		if err != nil {
			return "", err
		}
		req.Header.Set("Authorization", "Bearer "+c.Token)
		resp, err := c.HC.Do(req)
		if err != nil {
			return "", err
		}
		if resp.StatusCode == http.StatusTooManyRequests && attempt < 8 {
			wait := 10 * time.Second
			if s, err := strconv.Atoi(resp.Header.Get("Retry-After")); err == nil && s > 0 {
				wait = time.Duration(s) * time.Second
			}
			resp.Body.Close()
			c.Logf("rate limited on %s — waiting %s", method, wait)
			time.Sleep(wait)
			continue
		}
		var envelope struct {
			OK       bool   `json:"ok"`
			Error    string `json:"error"`
			Metadata struct {
				NextCursor string `json:"next_cursor"`
			} `json:"response_metadata"`
		}
		raw, err := readAll(resp)
		if err != nil {
			return "", err
		}
		if err := json.Unmarshal(raw, &envelope); err != nil {
			return "", fmt.Errorf("%s: %w", method, err)
		}
		if !envelope.OK {
			if envelope.Error == "missing_scope" {
				return "", fmt.Errorf("%s: the token is missing a scope — it needs users:read, channels:read, channels:history (and files:read for files)", method)
			}
			return "", fmt.Errorf("%s: %s", method, envelope.Error)
		}
		if out != nil {
			if err := json.Unmarshal(raw, out); err != nil {
				return "", fmt.Errorf("%s: %w", method, err)
			}
		}
		return envelope.Metadata.NextCursor, nil
	}
}

func readAll(resp *http.Response) ([]byte, error) {
	defer resp.Body.Close()
	return io.ReadAll(resp.Body)
}

func loadState(dir string) fetchState {
	state := fetchState{Channels: map[string]bool{}}
	data, err := os.ReadFile(filepath.Join(dir, "fetch-state.json"))
	if err == nil {
		_ = json.Unmarshal(data, &state)
	}
	if state.Channels == nil {
		state.Channels = map[string]bool{}
	}
	return state
}

func saveState(dir string, state fetchState) error {
	data, err := json.MarshalIndent(state, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(dir, "fetch-state.json"), data, 0o600)
}

func writeJSONFile(path string, v any) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return os.WriteFile(path, data, 0o600)
}
