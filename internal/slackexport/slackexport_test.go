package slackexport

import (
	"testing"
	"testing/fstest"
)

// fixture builds a small but realistic export: two humans (one with an empty
// display_name, exercising the fallback chain), a deleted user, an app bot,
// a channel with joins/topic noise, an edit, a thread, reactions (standard +
// skin-toned + custom), files (real, external, tombstoned), a /me line, a
// bot message, a message from an unknown (Slack Connect) author — and a
// dms.json that must be reported, not imported.
func fixture() fstest.MapFS {
	return fstest.MapFS{
		"users.json": {Data: []byte(`[
			{"id":"U1","name":"alice","profile":{"display_name":"Alice","real_name":"Alice Smith"}},
			{"id":"U2","name":"bsmith","profile":{"display_name":"","real_name":"Bob Smith"}},
			{"id":"U3","name":"carol","deleted":true,"profile":{"display_name":"Carol"}},
			{"id":"UBOT","name":"deploybot","is_bot":true,"profile":{"display_name":"DeployBot"}}
		]`)},
		"channels.json": {Data: []byte(`[
			{"id":"C1","name":"general","members":["U1","U2","U3"],"topic":{"value":"All hands"}},
			{"id":"C2","name":"random","members":["U1"]}
		]`)},
		"dms.json": {Data: []byte(`[]`)},
		"general/2023-11-14.json": {Data: []byte(`[
			{"type":"message","subtype":"channel_join","user":"U1","text":"<@U1> has joined","ts":"1699999999.000000"},
			{"type":"message","user":"U1","text":"hey <@U2>, see <https://example.com|the docs> &amp; ping <!here>","ts":"1700000000.000100",
			 "user_profile":{"display_name":"Alice (2023)"},
			 "reactions":[{"name":"+1","users":["U2","U3"]},{"name":"eyes::skin-tone-4","users":["U2"]},{"name":"party-parrot","users":["U2"]}]},
			{"type":"message","user":"U2","text":"in <#C2|random>?","ts":"1700000060.000200","edited":{"ts":"1700000070.000000"}},
			{"type":"message","subtype":"me_message","user":"U1","text":"waves","ts":"1700000120.000300"},
			{"type":"message","subtype":"bot_message","bot_id":"B9","username":"GitHub","text":"PR merged","ts":"1700000180.000400"},
			{"type":"message","user":"UEXT","text":"hello from outside","ts":"1700000240.000500"},
			{"type":"message","subtype":"tombstone","user":"U3","text":"This message was deleted.","ts":"1700000300.000600"},
			{"type":"message","user":"U1","text":"files!","ts":"1700000360.000700","files":[
				{"id":"F1","name":"pic.png","mimetype":"image/png","size":1234,"url_private":"https://files.slack.com/f1"},
				{"id":"F2","name":"doc","is_external":true,"url_private":"https://drive.google.com/x"},
				{"id":"F3","name":"gone.png","mode":"tombstone"}
			]}
		]`)},
		"general/2023-11-15.json": {Data: []byte(`[
			{"type":"message","user":"U2","text":"replying","ts":"1700086400.000100","thread_ts":"1700000000.000100"},
			{"type":"message","user":"U1","text":"root of a thread","ts":"1700086500.000200","thread_ts":"1700086500.000200"}
		]`)},
		"random/2023-11-14.json": {Data: []byte(`[
			{"type":"message","user":"U1","text":"quiet in here","ts":"1700000400.000100"}
		]`)},
	}
}

func TestParseExport(t *testing.T) {
	ex, err := Parse(fixture())
	if err != nil {
		t.Fatalf("Parse: %v", err)
	}

	// Users: fallback chain and flags.
	if ex.Users["U1"].Name != "Alice" || ex.Users["U2"].Name != "Bob Smith" {
		t.Fatalf("name fallback: U1=%q U2=%q", ex.Users["U1"].Name, ex.Users["U2"].Name)
	}
	if !ex.Users["U3"].Deleted || !ex.Users["UBOT"].IsBot {
		t.Fatalf("user flags: %+v %+v", ex.Users["U3"], ex.Users["UBOT"])
	}

	if len(ex.Channels) != 2 {
		t.Fatalf("channels: %d", len(ex.Channels))
	}
	general := ex.Channels[0]
	if general.Name != "general" || general.Topic != "All hands" || len(general.Members) != 3 {
		t.Fatalf("general: %+v", general)
	}

	// channel_join and the tombstone are dropped and counted; the remaining
	// eight messages are chronological across day files.
	if len(general.Messages) != 8 {
		for _, m := range general.Messages {
			t.Logf("  %s %q", m.TS, m.Text)
		}
		t.Fatalf("general messages: %d", len(general.Messages))
	}
	if ex.Stats.SkippedSubtypes["channel_join"] != 1 || ex.Stats.Tombstones != 1 {
		t.Fatalf("stats: %+v", ex.Stats)
	}
	for i := 1; i < len(general.Messages); i++ {
		if general.Messages[i-1].TsSeconds() > general.Messages[i].TsSeconds() {
			t.Fatalf("messages out of order at %d", i)
		}
	}

	m := general.Messages[0]
	// Mentions, links, @here, and entities translate; the per-message profile
	// snapshot beats users.json.
	if m.Text != "hey @Bob Smith, see the docs (https://example.com) & ping @here" {
		t.Fatalf("mrkdwn: %q", m.Text)
	}
	if m.Name != "Alice (2023)" {
		t.Fatalf("profile snapshot name: %q", m.Name)
	}
	if m.TsMillis() != 1700000000000 || m.TsSeconds() != 1700000000 {
		t.Fatalf("ts: %d / %d", m.TsMillis(), m.TsSeconds())
	}

	// Reactions: standard mapped, skin tone folded, custom unmapped + counted.
	if len(m.Reactions) != 3 {
		t.Fatalf("reactions: %+v", m.Reactions)
	}
	if m.Reactions[0].Emoji != "👍" || len(m.Reactions[0].UserIDs) != 2 {
		t.Fatalf("thumbsup: %+v", m.Reactions[0])
	}
	if m.Reactions[1].Emoji != "👀" || m.Reactions[1].Name != "eyes" {
		t.Fatalf("skin-toned eyes: %+v", m.Reactions[1])
	}
	if m.Reactions[2].Emoji != "" || ex.Stats.UnmappedEmoji["party-parrot"] != 1 {
		t.Fatalf("custom emoji: %+v stats=%+v", m.Reactions[2], ex.Stats.UnmappedEmoji)
	}

	// Edit flag, /me, bot message, unknown author.
	if edited := general.Messages[1]; !edited.Edited || edited.Text != "in #random?" {
		t.Fatalf("edited msg: %+v", edited)
	}
	if me := general.Messages[2]; !me.Action || me.Name != "Alice" {
		t.Fatalf("me_message: %+v", me)
	}
	if bot := general.Messages[3]; bot.UserID != "" || bot.BotID != "B9" || bot.Name != "GitHub" {
		t.Fatalf("bot message: %+v", bot)
	}
	if ext := general.Messages[4]; ext.UserID != "UEXT" || ext.Name != "" {
		t.Fatalf("unknown author: %+v", ext)
	}

	// Files: real, external, tombstoned.
	files := general.Messages[5].Files
	if len(files) != 3 || files[0].Tombstoned || !files[1].External || !files[2].Tombstoned {
		t.Fatalf("files: %+v", files)
	}
	if files[0].URLPrivate == "" || files[0].Mimetype != "image/png" {
		t.Fatalf("file meta: %+v", files[0])
	}

	// Threads: replies carry the root's ts; a root's self-reference is folded
	// to "" (not threaded from the importer's point of view).
	if reply := general.Messages[6]; reply.ThreadTS != "1700000000.000100" {
		t.Fatalf("thread reply: %+v", reply)
	}
	if root := general.Messages[7]; root.ThreadTS != "" {
		t.Fatalf("thread root should fold self-reference: %+v", root)
	}

	// Compliance-tier sources are reported, never parsed.
	if len(ex.Stats.PrivateSources) != 1 || ex.Stats.PrivateSources[0] != "dms.json" {
		t.Fatalf("private sources: %+v", ex.Stats.PrivateSources)
	}
}

func TestTsMillis(t *testing.T) {
	// The 6-digit fractional part is microsecond-scale: it truncates µs → ms.
	// Same-ms messages tie and stay ordered by insertion (server id).
	a := Message{TS: "1700000000.123456"}
	b := Message{TS: "1700000000.234567"}
	if a.TsMillis() != 1700000000123 || b.TsMillis() != 1700000000234 {
		t.Fatalf("µs→ms: %d / %d", a.TsMillis(), b.TsMillis())
	}
	if a.TsSeconds() != 1700000000 {
		t.Fatalf("seconds: %d", a.TsSeconds())
	}
}
