// Package slackexport parses a Slack workspace export (the admin-downloadable
// ZIP: users.json, channels.json, one JSON file per channel per day) into the
// shapes `eleven import slack` posts. Parsing only — no network, no keys; the
// orchestration layer decides what becomes a member, a thread, a message.
//
// Deliberate v1 scope (docs/slack-import.md): public channels only. DMs and
// private channels appear only in compliance-tier exports and importing them
// would let the operator read conversations Slack's own admin could not —
// Parse skips those sources and reports them in Stats instead.
package slackexport

import (
	"archive/zip"
	"encoding/json"
	"fmt"
	"io/fs"
	"sort"
	"strconv"
	"strings"
)

// Export is one parsed workspace export.
type Export struct {
	Users    map[string]User // by Slack user id
	Channels []Channel       // channels.json order
	Stats    Stats
}

// Stats reports what the parser saw but did not carry over — an importer
// surfaces these so nothing is silently dropped.
type Stats struct {
	SkippedSubtypes map[string]int // channel_join, channel_topic, … per subtype
	UnmappedEmoji   map[string]int // custom reaction shortcodes with no unicode
	PrivateSources  []string       // dms.json / groups.json / mpims.json found in the export
	Tombstones      int            // deleted-message placeholders skipped
}

// User is one users.json entry, its display name already resolved through
// Slack's fallback chain (display_name → real_name → name).
type User struct {
	ID      string
	Name    string
	Handle  string // the raw @handle (users.json "name") — collision tiebreaker
	Deleted bool
	IsBot   bool
}

// Channel is one public channel and its full, chronological message history.
type Channel struct {
	ID      string
	Name    string
	Topic   string
	Members []string // Slack user ids
	Messages []Message
}

// Message is one imported chat line.
type Message struct {
	TS       string // Slack's id-and-clock: "seconds.sequence", unique per channel
	ThreadTS string // the thread ROOT's ts ("" when not threaded; == TS on the root)
	UserID   string // "" for bot/app messages
	BotID    string // set for bot/app messages
	Name     string // display name at time of posting
	Text     string // mrkdwn already translated to plain text
	Action   bool   // a /me line
	Edited   bool   // export carries only the final text; this flags it
	Reactions []Reaction
	Files    []File
}

// Reaction is one emoji row under a message.
type Reaction struct {
	Emoji   string   // unicode ("" when the shortcode is a custom emoji we can't render)
	Name    string   // the original shortcode, without skin-tone suffix
	UserIDs []string // Slack user ids who reacted
}

// File is one attachment reference. The export carries metadata only — the
// bytes live behind URLPrivate and need a Slack token to fetch.
type File struct {
	ID         string
	Name       string
	Mimetype   string
	Size       int64
	URLPrivate string
	External   bool // hosted elsewhere (Google Drive etc) — link, don't fetch
	Tombstoned bool // deleted/hidden; nothing to fetch
}

// TsSeconds returns the message's epoch seconds.
func (m Message) TsSeconds() int64 { s, _ := splitTS(m.TS); return s }

// TsMillis returns the message's timestamp in ms — what an Eleven payload's
// `ts` carries. Slack's 6-digit fractional part is microsecond-scale (with
// uniqueness fudge), so this truncates µs → ms; messages landing in the same
// ms tie here and stay ordered by insertion order (server id), which is how
// clients sort anyway.
func (m Message) TsMillis() int64 {
	s, seq := splitTS(m.TS)
	return s*1000 + seq/1000
}

func splitTS(ts string) (secs, seq int64) {
	head, tail, _ := strings.Cut(ts, ".")
	secs, _ = strconv.ParseInt(head, 10, 64)
	seq, _ = strconv.ParseInt(tail, 10, 64)
	return secs, seq
}

// subtypes that are Slack workspace noise, not conversation — skipped and
// counted. (file_share, thread_broadcast, me_message and bot_message are
// conversation and handled.)
var skippedSubtypes = map[string]bool{
	"channel_join": true, "channel_leave": true, "channel_topic": true,
	"channel_purpose": true, "channel_name": true, "channel_archive": true,
	"channel_unarchive": true, "group_join": true, "group_leave": true,
	"pinned_item": true, "unpinned_item": true, "channel_canvas_updated": true,
	"huddle_thread": true, "bot_add": true, "bot_remove": true,
	"app_conversation_join": true, "reminder_add": true,
}

// privateSourceFiles are the compliance-export message sources v1 refuses to
// import (see the package comment).
var privateSourceFiles = []string{"dms.json", "groups.json", "mpims.json"}

// ReadZip parses an export ZIP from disk.
func ReadZip(path string) (*Export, error) {
	zr, err := zip.OpenReader(path)
	if err != nil {
		return nil, fmt.Errorf("slackexport: %w", err)
	}
	defer zr.Close()
	return Parse(zr)
}

// Parse parses an export presented as a filesystem — the ZIP root, or a
// directory (fstest.MapFS in tests). The layout is Slack's: users.json +
// channels.json at the root, then <channel-name>/<YYYY-MM-DD>.json day files.
func Parse(fsys fs.FS) (*Export, error) {
	ex := &Export{
		Users: map[string]User{},
		Stats: Stats{SkippedSubtypes: map[string]int{}, UnmappedEmoji: map[string]int{}},
	}

	var rawUsers []struct {
		ID      string `json:"id"`
		Name    string `json:"name"`
		Deleted bool   `json:"deleted"`
		IsBot   bool   `json:"is_bot"`
		Profile struct {
			DisplayName string `json:"display_name"`
			RealName    string `json:"real_name"`
		} `json:"profile"`
	}
	if err := readJSON(fsys, "users.json", &rawUsers); err != nil {
		return nil, err
	}
	for _, u := range rawUsers {
		name := firstNonEmpty(u.Profile.DisplayName, u.Profile.RealName, u.Name)
		ex.Users[u.ID] = User{ID: u.ID, Name: name, Handle: u.Name, Deleted: u.Deleted, IsBot: u.IsBot}
	}

	var rawChannels []struct {
		ID      string   `json:"id"`
		Name    string   `json:"name"`
		Members []string `json:"members"`
		Topic   struct {
			Value string `json:"value"`
		} `json:"topic"`
	}
	if err := readJSON(fsys, "channels.json", &rawChannels); err != nil {
		return nil, err
	}

	// Mention/emoji translation context, shared across channels.
	userNames := map[string]string{}
	for id, u := range ex.Users {
		userNames[id] = u.Name
	}
	channelNames := map[string]string{}
	for _, ch := range rawChannels {
		channelNames[ch.ID] = ch.Name
	}

	for _, ch := range rawChannels {
		c := Channel{ID: ch.ID, Name: ch.Name, Topic: ch.Topic.Value, Members: ch.Members}
		msgs, err := parseChannelDays(fsys, ch.Name, userNames, channelNames, &ex.Stats)
		if err != nil {
			return nil, fmt.Errorf("slackexport: channel %s: %w", ch.Name, err)
		}
		c.Messages = msgs
		ex.Channels = append(ex.Channels, c)
	}

	for _, f := range privateSourceFiles {
		if _, err := fs.Stat(fsys, f); err == nil {
			ex.Stats.PrivateSources = append(ex.Stats.PrivateSources, f)
		}
	}
	return ex, nil
}

// rawMessage is the superset of day-file fields we read.
type rawMessage struct {
	Type     string `json:"type"`
	Subtype  string `json:"subtype"`
	User     string `json:"user"`
	BotID    string `json:"bot_id"`
	Username string `json:"username"` // bot messages
	Text     string `json:"text"`
	TS       string `json:"ts"`
	ThreadTS string `json:"thread_ts"`
	Hidden   bool   `json:"hidden"`
	Edited   *struct {
		TS string `json:"ts"`
	} `json:"edited"`
	UserProfile *struct {
		DisplayName string `json:"display_name"`
		RealName    string `json:"real_name"`
		Name        string `json:"name"`
	} `json:"user_profile"`
	Reactions []struct {
		Name  string   `json:"name"`
		Users []string `json:"users"`
	} `json:"reactions"`
	Files []struct {
		ID         string `json:"id"`
		Name       string `json:"name"`
		Mimetype   string `json:"mimetype"`
		Size       int64  `json:"size"`
		URLPrivate string `json:"url_private"`
		IsExternal bool   `json:"is_external"`
		Mode       string `json:"mode"` // "tombstone" / "hidden_by_limit" have no bytes
	} `json:"files"`
}

func parseChannelDays(fsys fs.FS, channel string, userNames, channelNames map[string]string, stats *Stats) ([]Message, error) {
	days, err := fs.Glob(fsys, channel+"/*.json")
	if err != nil {
		return nil, err
	}
	sort.Strings(days) // YYYY-MM-DD sorts chronologically
	var out []Message
	for _, day := range days {
		var raw []rawMessage
		if err := readJSON(fsys, day, &raw); err != nil {
			return nil, fmt.Errorf("%s: %w", day, err)
		}
		for _, rm := range raw {
			if m, ok := foldMessage(rm, userNames, channelNames, stats); ok {
				out = append(out, m)
			}
		}
	}
	// Day files are per-day but thread replies are filed under the PARENT's
	// day in some export vintages — sort the channel as a whole by ts.
	sort.SliceStable(out, func(i, j int) bool {
		si, qi := splitTS(out[i].TS)
		sj, qj := splitTS(out[j].TS)
		return si < sj || (si == sj && qi < qj)
	})
	return out, nil
}

func foldMessage(rm rawMessage, userNames, channelNames map[string]string, stats *Stats) (Message, bool) {
	if rm.Type != "message" || rm.TS == "" {
		return Message{}, false
	}
	if rm.Subtype == "tombstone" || rm.Hidden {
		stats.Tombstones++
		return Message{}, false
	}
	if skippedSubtypes[rm.Subtype] {
		stats.SkippedSubtypes[rm.Subtype]++
		return Message{}, false
	}

	m := Message{
		TS:     rm.TS,
		UserID: rm.User,
		BotID:  rm.BotID,
		Text:   TranslateMrkdwn(rm.Text, userNames, channelNames),
		Action: rm.Subtype == "me_message",
		Edited: rm.Edited != nil,
	}
	// A root message's thread_ts equals its own ts; only replies carry a
	// distinct root reference.
	if rm.ThreadTS != "" && rm.ThreadTS != rm.TS {
		m.ThreadTS = rm.ThreadTS
	}
	// Name at time of posting: the per-message profile snapshot beats the
	// (current) users.json entry; bot messages carry a username instead.
	switch {
	case rm.UserProfile != nil:
		m.Name = firstNonEmpty(rm.UserProfile.DisplayName, rm.UserProfile.RealName, rm.UserProfile.Name)
	case rm.User != "":
		m.Name = userNames[rm.User]
	}
	if m.Name == "" && rm.Username != "" {
		m.Name = rm.Username
	}

	for _, r := range rm.Reactions {
		shortcode := stripSkinTone(r.Name)
		emoji := EmojiFor(shortcode)
		if emoji == "" {
			stats.UnmappedEmoji[shortcode] += len(r.Users)
		}
		m.Reactions = append(m.Reactions, Reaction{Emoji: emoji, Name: shortcode, UserIDs: r.Users})
	}
	for _, f := range rm.Files {
		m.Files = append(m.Files, File{
			ID: f.ID, Name: f.Name, Mimetype: f.Mimetype, Size: f.Size,
			URLPrivate: f.URLPrivate, External: f.IsExternal,
			Tombstoned: f.Mode == "tombstone" || f.Mode == "hidden_by_limit" || f.URLPrivate == "",
		})
	}
	return m, true
}

func readJSON(fsys fs.FS, name string, v any) error {
	data, err := fs.ReadFile(fsys, name)
	if err != nil {
		return fmt.Errorf("slackexport: %s: %w", name, err)
	}
	if err := json.Unmarshal(data, v); err != nil {
		return fmt.Errorf("slackexport: %s: %w", name, err)
	}
	return nil
}

func firstNonEmpty(ss ...string) string {
	for _, s := range ss {
		if strings.TrimSpace(s) != "" {
			return strings.TrimSpace(s)
		}
	}
	return ""
}

// stripSkinTone drops Slack's "::skin-tone-N" reaction suffix, so "+1" and
// "+1::skin-tone-4" fold to one shortcode.
func stripSkinTone(name string) string {
	if i := strings.Index(name, "::"); i >= 0 {
		return name[:i]
	}
	return name
}
